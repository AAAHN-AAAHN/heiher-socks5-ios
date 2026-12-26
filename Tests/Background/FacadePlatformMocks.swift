import Dispatch
import Foundation
#if canImport(Combine)
import Combine
#else
protocol ObservableObject: AnyObject {
    associatedtype ObjectWillChangePublisher = ObservableObjectPublisher
    var objectWillChange: ObjectWillChangePublisher { get }
}
// Keep the publisher type non-Sendable like Combine's actual declaration.
// Only this fixture's subscriber state and operations belong to MainActor.
final class ObservableObjectPublisher {
    @MainActor private var next = 0
    @MainActor private var observers: [Int: (()) -> Void] = [:]
    @MainActor init() {}
    @MainActor func sink(receiveValue: @escaping (()) -> Void) -> AnyCancellable {
        next += 1
        let id = next
        observers[id] = receiveValue
        return AnyCancellable { [weak self] in self?.observers.removeValue(forKey: id) }
    }
    @MainActor func send() { for callback in Array(observers.values) { callback(()) } }
}
@MainActor final class AnyCancellable {
    private let end: () -> Void
    init(_ end: @escaping () -> Void) { self.end = end }
    func cancel() { end() }
}
#endif

let installedApp = "/private/var/containers/Bundle/Application/A/Socks5.app"
let liveContainer = "/private/var/containers/Bundle/Application/B/LiveContainer.app"
/// How the process looks from inside: the installed app itself, unless a test changes
/// this before the first use of the audio service.
nonisolated(unsafe) var mainBundlePath = installedApp
nonisolated(unsafe) var loadedImages = [LoadedImage(path: installedApp + "/Socks5")]
struct LoadedImage {
    let path: String
    var type = MH_EXECUTE
}

let MH_EXECUTE: Int32 = 2
let MH_DYLIB: Int32 = 6
struct mach_header { let filetype: UInt32 }
func _dyld_image_count() -> UInt32 { UInt32(loadedImages.count) }
func _dyld_get_image_header(_ index: UInt32) -> UnsafePointer<mach_header>? {
    guard index < loadedImages.count else { return nil }
    let header = UnsafeMutablePointer<mach_header>.allocate(capacity: 1)
    header.initialize(to: mach_header(filetype: UInt32(loadedImages[Int(index)].type)))
    return UnsafePointer(header)
}
func _dyld_get_image_name(_ index: UInt32) -> UnsafePointer<CChar>? {
    guard index < loadedImages.count, let copy = strdup(loadedImages[Int(index)].path) else { return nil }
    return UnsafePointer(copy)
}

/// The bundled file is wherever the test puts it.
enum Bundle {
    static let main = Files()
    struct Files: Sendable {
        var bundlePath: String { mainBundlePath }
        func url(forResource name: String, withExtension type: String) -> URL? {
            AudioSim.shared.enter("asset")
            return AudioSim.shared.use { $0.asset }
        }
    }
}

/// Both ways to get execution time, with what the system would do about them.
final class ExecutionTimeSim: @unchecked Sendable {
    static let shared = ExecutionTimeSim()
    struct World {
        var tasks: [Int: @MainActor @Sendable () -> Void] = [:]
        var begun: [(name: String?, main: Bool)] = []
        var ended: [(id: Int, main: Bool, inHandler: Bool)] = []
        var wrongEnds = 0
        var activities: [@Sendable (Bool) -> Void] = [] // Blocks that hold their assertion.
        var activitiesBegun = 0
        var activitiesReturned = 0
        var expiring = false
        var refuses = false
        var expiresFirst = false // Expiration arrives before the request returns.
        var hold = false // The next request waits for `release`.
        var held = false
    }
    private let lock = NSLock()
    private var world = World()
    let release = DispatchSemaphore(value: 0)
    func use<Result>(_ body: (inout World) -> Result) -> Result {
        lock.lock(); defer { lock.unlock() }
        return body(&world)
    }
    func waitIfHeld() {
        guard use({ world in defer { world.hold = false }; world.held = world.hold; return world.hold }) else { return }
        release.wait()
        use { $0.held = false }
    }
    /// The system calls each handler on main and expects the end before it returns.
    @MainActor func expireTasks() {
        let handlers = use { world -> [@MainActor @Sendable () -> Void] in
            world.expiring = true
            return Array(world.tasks.values)
        }
        for handler in handlers { handler() }
        use { $0.expiring = false }
    }
    /// The system executes a running block a second time with true.
    func expireActivities() { for block in use({ $0.activities }) { block(true) } }
}

struct UIBackgroundTaskIdentifier: RawRepresentable, Hashable, Sendable {
    let rawValue: Int
    static let invalid = Self(rawValue: 0)
}

@MainActor final class UIApplication {
    enum State { case active, inactive, background }
    static let shared = UIApplication()
    var applicationState = State.active
    nonisolated static let willResignActiveNotification = Notification.Name("WillResignActive")
    nonisolated static let didEnterBackgroundNotification = Notification.Name("DidEnterBackground")
    nonisolated static let willEnterForegroundNotification = Notification.Name("WillEnterForeground")
    nonisolated static let protectedDataDidBecomeAvailableNotification = Notification.Name("ProtectedDataAvailable")

    nonisolated func beginBackgroundTask(withName name: String?,
                                         expirationHandler: (@MainActor @Sendable () -> Void)? = nil) -> UIBackgroundTaskIdentifier {
        let sim = ExecutionTimeSim.shared
        let id = sim.use { world -> Int in
            world.begun.append((name, Thread.isMainThread))
            guard !world.refuses else { return 0 }
            let emptyHandler: @MainActor @Sendable () -> Void = {}
            world.tasks[world.begun.count] = expirationHandler ?? emptyHandler
            return world.begun.count
        }
        sim.waitIfHeld()
        if sim.use({ $0.expiresFirst }) { DispatchQueue.main.sync { sim.expireTasks() } }
        return UIBackgroundTaskIdentifier(rawValue: id)
    }
    nonisolated func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        ExecutionTimeSim.shared.use { world in
            if world.tasks.removeValue(forKey: identifier.rawValue) == nil { world.wrongEnds += 1 }
            world.ended.append((identifier.rawValue, Thread.isMainThread, world.expiring))
        }
    }
}

extension ProcessInfo {
    func performExpiringActivity(withReason reason: String, using block: @escaping @Sendable (Bool) -> Void) {
        let sim = ExecutionTimeSim.shared
        sim.use { $0.activitiesBegun += 1 }
        DispatchQueue.global().async {
            sim.waitIfHeld()
            guard !sim.use({ $0.refuses }) else { block(true); return }
            sim.use { $0.activities.append(block) }
            block(false)
            sim.use { $0.activities.removeFirst(); $0.activitiesReturned += 1 }
        }
    }
}

protocol CLLocationManagerDelegate: AnyObject {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager)
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation])
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error)
}
enum CLAuthorizationStatus { case notDetermined, authorizedAlways, authorizedWhenInUse, denied, restricted }
let kCLLocationAccuracyThreeKilometers = 3000.0
let kCLDistanceFilterNone = -1.0
struct CLLocation {}
struct CLError: Error {
    enum Code { case denied, locationUnknown }
    let code: Code
}

@MainActor final class CLLocationManager {
    static var authorization = CLAuthorizationStatus.authorizedAlways
    static var instances: [CLLocationManager] = []
    static var notifiesNewDelegate = false // While it is being set, otherwise a test calls it.
    static var duringStop: ((CLLocationManager) -> Void)? // Runs once inside the next stop.
    weak var delegate: CLLocationManagerDelegate? {
        didSet { if Self.notifiesNewDelegate { delegate?.locationManagerDidChangeAuthorization(self) } }
    }
    var authorizationStatus: CLAuthorizationStatus { Self.authorization }
    var desiredAccuracy = 0.0
    var distanceFilter = 0.0
    var allowsBackgroundLocationUpdates = false
    var showsBackgroundLocationIndicator = false
    var pausesLocationUpdatesAutomatically = true
    var configured: Bool {
        desiredAccuracy == kCLLocationAccuracyThreeKilometers && distanceFilter == kCLDistanceFilterNone
            && allowsBackgroundLocationUpdates && showsBackgroundLocationIndicator && !pausesLocationUpdatesAutomatically
    }
    var startedConfigured = false
    var starts = 0
    var stops = 0
    var requests = 0
    init() { Self.instances.append(self) }
    func requestAlwaysAuthorization() { requests += 1 }
    func startUpdatingLocation() { starts += 1; startedConfigured = configured }
    func stopUpdatingLocation() {
        stops += 1
        let body = Self.duringStop
        Self.duringStop = nil
        body?(self)
    }
}
