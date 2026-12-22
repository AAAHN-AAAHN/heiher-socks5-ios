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
    private var ended = false
    private var giveBack: (@Sendable () -> Void)?

    init(provider: @escaping Provider, expired: @escaping @Sendable () -> Void = {}) {
        self.provider = provider
        self.expired = expired
    }

    /// Returns when the request has returned, with or without a grant.
    func start() {
        lock.lock()
        let wanted = !ended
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
extension RecoveryExecutionLease {
    /// Chosen once for the process that runs the app. An app extension cannot rely on
    /// UIApplication background tasks. LiveContainer runs a guest app either in its own
    /// app process or in its LiveProcess extension and reports the guest's bundle and
    /// executable path in both. The first loaded image is still the real executable.
    @MainActor static func platformProvider() -> Provider {
        let image: UnsafePointer<CChar>? = _dyld_get_image_name(0)
        let path = image.map { String(cString: $0) } ?? ""
        return path.contains(".appex/") ? expiringActivity : backgroundTask(UIApplication.shared)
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
