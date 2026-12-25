import Dispatch
import Foundation

/// Stand-in for AVFAudio on the host. It follows the documented session and player
/// behaviour, records every call and lets a test hold, reject or interrupt one.
/// Outcomes are controlled; nothing here proves what a device does.
final class AudioSim: @unchecked Sendable {
    static let shared = AudioSim()
    /// Selects the iOS 27 session API and is set once, before the app code runs.
    nonisolated(unsafe) static var modern = true
    /// The protection that is missing in this run, see check_audio.py.
    nonisolated(unsafe) static var without = -1
    static let queueKey = DispatchSpecificKey<Bool>()
    static var now: Double { ProcessInfo.processInfo.systemUptime }

    struct World {
        // Recorded.
        var calls: [String] = []
        var running = 0
        var peakRunning = 0
        var offQueue = 0
        var players = 0
        var peakPlayers = 0
        var created = 0
        var typeHints: [String?] = []
        var wrong: Set<String> = [] // Calls with another argument than the app should give.
        var delegates: [any AVAudioPlayerDelegate] = []
        // The state of the simulated system.
        var asset: URL?
        var category = AVAudioSession.Category.soloAmbient
        var mode = AVAudioSession.Mode.default
        var options: AVAudioSession.CategoryOptions = []
        var active = false
        var playing = false
        var servicesUp = true
        var server = 0 // Raised by a reset of the media services; older players are dead.
        var configured: Int? // The server for which the session was set up.
        var refusesActivation = false
        var stillAt: Double? // The player claims to play but stays at this position.
        var deviceClock = true // False: no player is connected, the clock reads 0.
        var rateEnabled = false
        // Requested by a test, by call name.
        var reject: [String: Int] = [:]
        var delay: [String: Double] = [:]
        var hold: Set<String> = [] // The next such call waits for `release`.
        var held: String?
        var hook: [String: @Sendable () -> Void] = [:] // Runs once inside the next such call.
        var holdReceipt: Set<String> = [] // The next such request is answered by `deliver`.
        var receipts: [@Sendable () -> Void] = []
        var repeatReceipt = false // Every answer comes twice, and once more during the next request.
        var answered: (@Sendable () -> Void)?
    }
    private let lock = NSLock()
    private var world = World()
    let release = DispatchSemaphore(value: 0)

    func use<Result>(_ body: (inout World) -> Result) -> Result {
        lock.lock(); defer { lock.unlock() }
        return body(&world)
    }
    func count(_ name: String) -> Int { use { $0.calls.filter { $0 == name }.count } }

    /// One entered API call. Returns false if the test rejects it.
    @discardableResult
    func enter(_ name: String) -> Bool {
        let (hook, hold, delay, accepted) = use { world -> ((@Sendable () -> Void)?, Bool, Double, Bool) in
            world.calls.append(name)
            world.running += 1
            world.peakRunning = max(world.peakRunning, world.running)
            if DispatchQueue.getSpecific(key: Self.queueKey) != true { world.offQueue += 1 }
            let hold = world.hold.remove(name) != nil
            if hold { world.held = name }
            let rejections = world.reject[name] ?? 0
            if rejections > 0 { world.reject[name] = rejections - 1 }
            return (world.hook.removeValue(forKey: name), hold, world.delay[name] ?? 0, rejections == 0)
        }
        hook?()
        if hold { release.wait() }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        use { world in
            world.running -= 1
            if hold { world.held = nil }
        }
        return accepted
    }
    /// The app ignores some errors, so a wrong argument is kept until the test looks.
    func expect(_ condition: Bool, _ name: String) { if !condition { use { _ = $0.wrong.insert(name) } } }
    func deliver() {
        let receipts = use { world -> [@Sendable () -> Void] in
            defer { world.receipts = [] }
            return world.receipts
        }
        for receipt in receipts { receipt() }
    }
    static func error(_ code: Int) -> NSError { NSError(domain: "AudioSim", code: code) }

    // System events, posted like the system posts them.
    static func post(_ name: Notification.Name, _ info: [String: Any] = [:]) {
        NotificationCenter.default.post(name: name, object: nil, userInfo: info)
    }
    func interrupt(refusesActivation: Bool = false, posts: Bool = true) {
        use { $0.active = false; $0.playing = false; $0.refusesActivation = refusesActivation }
        guard posts else { return }
        Self.post(AVAudioSession.interruptionNotification,
                  [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        guard Self.modern else { return }
        Self.post(AVAudioSession.didBecomeInactiveNotification,
                  [AVAudioSession.deactivationContextKey: AVAudioSession.DeactivationContext(.system)])
    }
    func endInterruption(shouldResume: Bool = true) {
        use { $0.refusesActivation = false }
        Self.post(AVAudioSession.interruptionNotification,
                  [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                   AVAudioSessionInterruptionOptionKey: shouldResume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0])
    }
    /// The session reports the same configuration afterwards, although it is gone.
    func resetServices(posts: Bool = true) {
        use { $0.active = false; $0.playing = false; $0.servicesUp = true; $0.server += 1 }
        if posts { Self.post(AVAudioSession.mediaServicesWereResetNotification) }
    }
}

let AVAudioSessionInterruptionTypeKey = "InterruptionType"
let AVAudioSessionInterruptionOptionKey = "InterruptionOption"

struct AVAudioSessionActivationOptions: OptionSet, Sendable { let rawValue: UInt }
struct AVAudioSessionDeactivationOptions: OptionSet, Sendable {
    let rawValue: UInt
    static let notifyOthersOnDeactivation = Self(rawValue: 1)
}

final class AVAudioSession: @unchecked Sendable {
    enum Category: Sendable { case playback, soloAmbient }
    enum Mode: Sendable { case `default`, moviePlayback }
    struct CategoryOptions: OptionSet, Sendable {
        let rawValue: UInt
        static let mixWithOthers = Self(rawValue: 1), duckOthers = Self(rawValue: 2)
    }
    struct SetActiveOptions: OptionSet, Sendable {
        let rawValue: UInt
        static let notifyOthersOnDeactivation = Self(rawValue: 1)
    }
    enum InterruptionType: UInt { case ended = 0, began = 1 }
    struct InterruptionOptions: OptionSet, Sendable {
        let rawValue: UInt
        static let shouldResume = Self(rawValue: 1)
    }
    enum DeactivationSource: Sendable { case app, system }
    final class DeactivationContext: Sendable {
        let source: DeactivationSource
        init(_ source: DeactivationSource) { self.source = source }
    }
    enum ResumptionRecommendation: Sendable { case shouldResume, shouldNotResume }
    final class ResumptionContext: Sendable {
        let recommendation: ResumptionRecommendation
        init(_ recommendation: ResumptionRecommendation) { self.recommendation = recommendation }
    }
    static let deactivationContextKey = "DeactivationContext"
    static let resumptionContextKey = "ResumptionContext"
    static let interruptionNotification = Notification.Name("Interruption")
    static let routeChangeNotification = Notification.Name("RouteChange")
    static let mediaServicesWereLostNotification = Notification.Name("ServicesLost")
    static let mediaServicesWereResetNotification = Notification.Name("ServicesReset")
    static let silenceSecondaryAudioHintNotification = Notification.Name("SecondaryAudioHint")
    static let spatialPlaybackCapabilitiesChangedNotification = Notification.Name("SpatialCapabilities")
    static let renderingModeChangeNotification = Notification.Name("RenderingMode")
    static let renderingCapabilitiesChangeNotification = Notification.Name("RenderingCapabilities")
    static let outputMuteStateChangeNotification = Notification.Name("OutputMute")
    static let userIntentToUnmuteOutputNotification = Notification.Name("UnmuteIntent")
    static let didBecomeActiveNotification = Notification.Name("SessionActive")
    static let didBecomeInactiveNotification = Notification.Name("SessionInactive")
    static let resumptionRecommendationNotification = Notification.Name("ResumptionRecommendation")

    private static let instance = AVAudioSession()
    private var sim: AudioSim { .shared }
    static func sharedInstance() -> AVAudioSession { AudioSim.shared.enter("session"); return instance }
    var category: Category { sim.enter("category-get"); return sim.use { $0.category } }
    var mode: Mode { sim.enter("mode-get"); return sim.use { $0.mode } }
    var categoryOptions: CategoryOptions { sim.enter("options-get"); return sim.use { $0.options } }
    var ioBufferDuration: Double { sim.enter("buffer-get"); return 0.0213 }
    func setCategory(_ category: Category, mode: Mode, options: CategoryOptions = []) throws {
        guard sim.enter("category-set"), sim.use({ $0.servicesUp }) else { throw AudioSim.error(1) }
        sim.use { $0.category = category; $0.mode = mode; $0.options = options; $0.configured = $0.server }
    }
    func setPrefersNoInterruptionsFromSystemAlerts(_ value: Bool) throws {
        sim.expect(value, "alerts")
        if !sim.enter("alerts") { throw AudioSim.error(2) }
    }
    func setPrefersInterruptionOnRouteDisconnect(_ value: Bool) throws {
        sim.expect(!value, "disconnect")
        if !sim.enter("disconnect") { throw AudioSim.error(3) }
    }
    private func change(_ active: Bool, _ accepted: Bool) -> NSError? {
        sim.use { world in
            guard accepted, world.servicesUp, !(active && world.refusesActivation) else { return AudioSim.error(4) }
            world.active = active
            if !active { world.playing = false }
            return nil
        }
    }
    private func request(_ active: Bool, _ handler: @escaping @Sendable (Bool, Error?) -> Void) {
        let name = active ? "activate" : "deactivate"
        let accepted = sim.enter(name)
        let receipt: @Sendable () -> Void = {
            let error = self.change(active, accepted), answer: @Sendable () -> Void = { handler(error == nil, error) }
            answer()
            guard self.sim.use({ $0.repeatReceipt }) else { return }
            answer()
            self.sim.use { $0.answered = answer }
        }
        sim.use { $0.answered }?()
        let held = sim.use { world -> Bool in
            guard world.holdReceipt.remove(name) != nil else { return false }
            world.receipts.append(receipt)
            return true
        }
        if !held { DispatchQueue.global().async(execute: receipt) }
    }
    func activate(options: AVAudioSessionActivationOptions, completionHandler: @escaping @Sendable (Bool, Error?) -> Void) {
        request(true, completionHandler)
    }
    func deactivate(options: AVAudioSessionDeactivationOptions, completionHandler: @escaping @Sendable (Bool, Error?) -> Void) {
        sim.expect(options == .notifyOthersOnDeactivation, "deactivate")
        request(false, completionHandler)
    }
    func setActive(_ active: Bool, options: SetActiveOptions) throws {
        let name = active ? "activate" : "deactivate"
        sim.expect(options == (active ? [] : .notifyOthersOnDeactivation), name)
        if let error = change(active, sim.enter(name)) { throw error }
    }
}

protocol AVAudioPlayerDelegate: AnyObject, Sendable {
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool)
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?)
}

final class AVAudioPlayer: @unchecked Sendable {
    /// The argument of a delegate call made by a test. It never plays.
    static let other = AVAudioPlayer()
    private let server: Int
    private var startedAt = 0.0
    private weak var receiver: (any AVAudioPlayerDelegate)?
    private var sim: AudioSim { .shared }
    private var alive: Bool { sim.use { $0.servicesUp && $0.server == server } }

    init(data: Data, fileTypeHint: String?) throws {
        let sim = AudioSim.shared
        guard sim.enter("player-init"), sim.use({ $0.servicesUp }), data.count == 844 else { throw AudioSim.error(5) }
        server = sim.use { world in
            world.typeHints.append(fileTypeHint)
            world.created += 1
            world.players += 1
            world.peakPlayers = max(world.peakPlayers, world.players)
            return world.server
        }
    }
    private init() { server = -1 }
    deinit { sim.use { $0.players -= 1 } }
    var numberOfLoops = 0 { didSet { sim.enter("loops") } }
    var delegate: (any AVAudioPlayerDelegate)? {
        get { receiver }
        set {
            sim.enter("delegate")
            receiver = newValue
            if let newValue { sim.use { $0.delegates.append(newValue) } }
        }
    }
    var isPlaying: Bool { sim.enter("playing-get"); return alive && sim.use { $0.playing } }
    var currentTime: Double {
        sim.enter("position-get")
        let elapsed = AudioSim.now - startedAt
        return sim.use { $0.stillAt } ?? elapsed.truncatingRemainder(dividingBy: 0.05)
    }
    var deviceCurrentTime: Double { sim.enter("clock-get"); return sim.use { $0.deviceClock } ? AudioSim.now : 0 }
    var duration: Double { sim.enter("duration-get"); return 0.05 }
    var enableRate: Bool { sim.enter("rate-enabled-get"); return sim.use { $0.rateEnabled } }
    var rate: Float { sim.enter("rate-get"); return 1 }
    func prepareToPlay() -> Bool { sim.enter("prepare") && alive }
    func play() -> Bool {
        guard sim.enter("play"), alive, numberOfLoops == -1 else { return false }
        return sim.use { world in
            guard world.active, world.configured == world.server else { return false }
            startedAt = AudioSim.now
            world.playing = true
            return true
        }
    }
    func stop() { sim.enter("stop"); sim.use { $0.playing = false } }
}
