import Foundation
#if canImport(UIKit)
import MachO
import UIKit
#endif

/// Finite execution time for one recovery episode in the background. It is not a
/// cancellation handle and is never renewed. Whatever comes first gives it back once:
/// the end of the recovery, its expiration or the release of this object.
final class RecoveryExecutionLease: @unchecked Sendable {
    /// Requests execution time and returns how to give it back, or nil without a grant.
    /// `expired` may be called on any thread, even before the request returns.
    typealias Provider = @Sendable (_ expired: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)?

    private let provider: Provider
    private let expired: @Sendable () -> Void
    private let lock = NSLock()
    private var requested = false
    private var ended = false
    private var giveBack: (@Sendable () -> Void)?

    init(provider: @escaping Provider, expired: @escaping @Sendable () -> Void = {}) {
        self.provider = provider
        self.expired = expired
    }

    /// Only the first call requests the time, and returns with the answer. Another one
    /// returns at once.
    func start() {
        lock.lock()
        let wanted = !ended && !requested
        requested = true
        lock.unlock()
        guard wanted else { return }
        let granted = provider { [weak self] in
            guard let self, finish() else { return }
            expired()
        }
        lock.lock()
        let late = ended // Finished or expired while the request was still running.
        if !late { giveBack = granted }
        lock.unlock()
        if late { granted?() }
    }

    /// Ends the claim on the calling thread. Returns false if it had already ended.
    @discardableResult
    func finish() -> Bool {
        lock.lock()
        let first = !ended
        ended = true
        let end = giveBack
        giveBack = nil
        lock.unlock()
        end?()
        return first
    }

    deinit { finish() }
}

#if canImport(UIKit)
/// The process that runs the app, which decides how to get execution time and whose the
/// audio session is. Whatever is not certain counts as `guest`.
enum ProcessKind {
    case app // The app itself, for example installed by SideStore.
    case appExtension // LiveProcess, in which LiveContainer runs a guest for multitasking.
    case guest // Another app, for example LiveContainer without multitasking.

    /// Found out once. LiveContainer gives a guest the guest's own main bundle, but the
    /// list of loaded images still names the program that iOS has started.
    static let current: ProcessKind = {
        guard let image = mainImage else { return .guest }
        // LiveContainer can hide itself from that list, but it sets the second variable for
        // every guest, and the first one in its extension.
        if image.contains(".appex/") || getenv("LP_HOME_PATH") != nil { return .appExtension }
        guard getenv("LC_HOME_PATH") == nil else { return .guest }
        return resolved(image).hasPrefix(resolved(Bundle.main.bundlePath) + "/") ? .app : .guest
    }()

    /// Not simply the first image: libraries that Xcode inserts come before the program.
    private static var mainImage: String? {
        for index in 0..<_dyld_image_count() {
            let header: UnsafePointer<mach_header>? = _dyld_get_image_header(index)
            guard header?.pointee.filetype == UInt32(MH_EXECUTE) else { continue }
            let name: UnsafePointer<CChar>? = _dyld_get_image_name(index)
            return name.map { String(cString: $0) }
        }
        return nil
    }

    /// Follows links such as /var, which leads to /private/var.
    private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}

extension RecoveryExecutionLease {
    /// An app extension cannot rely on UIApplication background tasks.
    @MainActor static func platformProvider() -> Provider {
        ProcessKind.current == .appExtension ? expiringActivity : backgroundTask(UIApplication.shared)
    }

    private static func backgroundTask(_ app: UIApplication) -> Provider {
        // Both calls are documented as safe on any thread; expiration arrives on main.
        return { expired in
            let id = app.beginBackgroundTask(withName: "Loop sound recovery") { expired() }
            guard id != .invalid else { return nil }
            return { app.endBackgroundTask(id) }
        }
    }

    /// The system protects the process while the first block runs. It calls the block
    /// with true, possibly as the only call, when there is no execution time (left).
    private static let expiringActivity: Provider = { expired in
        let ended = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Loop sound recovery") { expiring in
            if expiring { expired() } else { ended.wait() }
        }
        return { ended.signal() }
    }
}
#endif
