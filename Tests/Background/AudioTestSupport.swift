import Dispatch
import Foundation

/// A value shared between a test and the queues of the app.
final class Shared<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func use<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}

/// Every case runs in its own process. The marker names the broken behaviour.
func check(_ condition: Bool, _ marker: String, _ detail: @autoclosure () -> String = "") {
    if condition { return }
    FileHandle.standardError.write(Data("FAIL \(marker) \(detail())\n".utf8))
    exit(1)
}

/// A generous limit: these waits end with the event, so load only makes them longer.
@MainActor func until(_ marker: String, timeout: Double = 10, _ condition: () -> Bool) async {
    let end = AudioSim.now + timeout
    while !condition() {
        check(AudioSim.now < end, marker)
        await pause(0.001)
    }
}
func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
/// Keeps the calling thread busy, above all the main thread, which `pause` would free.
func block(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }

typealias AudioCase = @MainActor @Sendable () async -> Void

/// One owner of a service and everything its screen has shown.
@MainActor final class Screen {
    let service: LoopAudioService
    let shown = Shared<[LoopAudioService.State]>([])
    private(set) var owner: UInt64 = 0

    init(_ service: LoopAudioService) {
        self.service = service
        owner = service.register { [shown] state in shown.use { $0.append(state) } }
    }
    var text: String { shown.use { $0.last?.text ?? "" } }
    var detail: String { shown.use { $0.last?.detail ?? "" } }
    var playing: Bool { text == "Playing silent WAV continuously" }
    /// Off has done all its work, even if the system refused to release the session.
    var ended: Bool { text.hasPrefix("Off") && !text.contains("stopping") && !text.contains("waiting") }

    func on(explicit: Bool = true) { service.setEnabled(true, owner: owner, explicit: explicit) }
    func off() { service.setEnabled(false, owner: owner) }
    func diagnostics() async -> LoopAudioService.Diagnostics {
        await withCheckedContinuation { continuation in
            service.diagnostics { continuation.resume(returning: $0) }
        }
    }
    /// The same without letting the main thread go.
    func diagnosticsNow() -> LoopAudioService.Diagnostics {
        let answer = Shared<LoopAudioService.Diagnostics?>(nil), done = DispatchSemaphore(value: 0)
        service.diagnostics { value in answer.use { $0 = value }; done.signal() }
        done.wait()
        return answer.use { $0! }
    }
    func startPlaying() async {
        on()
        await until("START_DID_NOT_PLAY") { playing }
    }
    /// Waits for a regular check that finds playback going on, which ends a failure for good.
    func keepPlaying(_ checks: () -> Int) async {
        let before = checks()
        await until("PLAYBACK_DID_NOT_LAST") { checks() > before && diagnosticsNow().operation == nil && playing }
    }
    /// Off is accepted synchronously and "Off" is also the initial text. The end of the
    /// work it started therefore comes first; the text must follow.
    func settle() async {
        let end = AudioSim.now + 10
        while await diagnostics().operation != nil {
            check(AudioSim.now < end, "OFF_DID_NOT_SETTLE")
            await pause(0.001)
        }
        await until("OFF_DID_NOT_SETTLE") { ended }
    }
    /// Turns Off, leaves the service and checks that nothing is left behind.
    func close(_ endpoint: ScriptedEndpoint? = nil) async {
        off()
        await settle()
        service.unregister(owner)
        let end = await diagnostics()
        check(end.operation == nil && !end.timerActive && end.scheduledIngress == 0, "OFF_LEFT_WORK")
        check(end.records.count <= 64, "DIAGNOSTICS_GREW")
        if let endpoint {
            check(endpoint.use { !$0.playing }, "OFF_LEFT_PLAYBACK")
        } else {
            AudioSim.shared.use { world in
                check(!world.playing && !world.active && world.players == 0, "OFF_LEFT_PLAYBACK")
                check(world.peakPlayers <= 1, "MORE_THAN_ONE_PLAYER")
                check(world.peakRunning <= 1 && world.offQueue == 0, "AUDIO_CALL_OUTSIDE_THE_IO_LANE")
                check(world.wrong.isEmpty, "WRONG_ARGUMENT", "\(world.wrong)")
            }
        }
    }
}

/// Scripted audio operations; the control queue cannot tell them from the real endpoint.
final class ScriptedEndpoint: LoopAudioEndpoint, @unchecked Sendable {
    struct Script {
        var log: [(name: String, rebuild: Bool, epoch: UInt64, at: Double)] = []
        var playing = false
        var generation: UInt64 = 0
        var still = false
        var failures = 0
        var error = "Controlled rejection"
        var invalidAsset = false
        var hold: Set<String> = [] // Such commands wait for `reply`.
        var duration = 0.0 // Of a start.
        var repeats = false
        var onStart: (@Sendable () -> Void)? // Runs right after a start took effect.
    }
    enum Outcome { case healthy, stopped, misconfigured, failed, invalidAsset }
    private struct Pending {
        let name: String
        let context: LoopAudioService.Context
        let completion: @Sendable (LoopAudioService.Reply) -> Void
    }
    private let lock = NSLock()
    private var script = Script()
    private var pending: Pending?

    func use<Result>(_ body: (inout Script) -> Result) -> Result {
        lock.lock(); defer { lock.unlock() }
        return body(&script)
    }
    func count(_ name: String) -> Int { use { $0.log.filter { $0.name == name }.count } }
    func times(_ name: String) -> [Double] { use { $0.log.filter { $0.name == name }.map(\.at) } }
    var names: [String] { use { $0.log.map(\.name) } }
    var waiting: String? { lock.lock(); defer { lock.unlock() }; return pending?.name }
    var revoked: Bool { lock.lock(); let held = pending; lock.unlock(); return held.map { !$0.context.mayStart() } ?? false }

    // Nothing here is reported by a session or a player.
    func bind(_ relay: LoopAudioService.EndpointRelay) {}
    func receiveSession(_ receipt: LoopAudioService.SessionReceipt) {}
    func receiveDelegate(_ receipt: LoopAudioService.DelegateReceipt) {}

    func perform(_ command: LoopAudioService.Command, context: LoopAudioService.Context,
                 completion: @escaping @Sendable (LoopAudioService.Reply) -> Void) {
        let name: String, rebuild: Bool
        switch command {
        case .start(let recreate): name = "start"; rebuild = recreate; context.phase(.activating)
        case .inspect: name = "inspect"; rebuild = false; context.phase(.inspecting)
        case .stop: name = "stop"; rebuild = false; context.phase(.deactivating)
        }
        let (held, duration) = use { script -> (Bool, Double) in
            script.log.append((name, rebuild, context.epoch, AudioSim.now))
            return (script.hold.contains(name), name == "start" ? script.duration : 0)
        }
        if held {
            lock.lock(); defer { lock.unlock() }
            check(pending == nil, "OPERATIONS_OVERLAPPED")
            pending = Pending(name: name, context: context, completion: completion)
            return
        }
        if duration > 0 { Thread.sleep(forTimeInterval: duration) }
        let onStart = use { script -> (@Sendable () -> Void)? in
            switch name {
            case "stop": script.playing = false
            case "start" where script.failures > 0: script.failures -= 1
            case "start" where context.mayStart() && !script.invalidAsset:
                script.playing = true
                script.generation += 1
                return script.onStart
            default: break
            }
            return nil
        }
        var reply = result(use { $0.playing } ? .healthy : name == "inspect" ? .stopped : .failed, context)
        if name == "stop" { reply = .init() }
        if name == "start" {
            if !context.mayStart() { reply = .init(superseded: true) }
            else if use({ $0.invalidAsset }) { reply = result(.invalidAsset, context) }
        }
        onStart?()
        completion(reply)
        if use({ $0.repeats }) { completion(reply) }
    }

    func result(_ outcome: Outcome, _ context: LoopAudioService.Context) -> LoopAudioService.Reply {
        switch outcome {
        case .healthy:
            let now = AudioSim.now
            let (generation, still) = use { ($0.generation, $0.still) }
            return .init(sample: .init(generation: generation, epoch: context.epoch, playing: true, configured: true,
                position: still ? 0.0125 : now.truncatingRemainder(dividingBy: 0.05), deviceTime: now,
                duration: 0.05, rate: 1, startedAt: now, finishedAt: now, bufferDuration: 0.0213))
        case .stopped: return .init(knownFailure: .stopped)
        case .misconfigured: return .init(knownFailure: .configurationMismatch)
        case .failed: return .init(error: use { $0.error })
        case .invalidAsset: return .init(error: "Silence.wav is missing", invalidAsset: true)
        }
    }
    /// Lets the waiting command return.
    func reply(_ outcome: Outcome) {
        lock.lock()
        let held = pending
        pending = nil
        lock.unlock()
        guard let held else { return check(false, "FIXTURE_NOTHING_WAITS") }
        use { script in
            if held.name == "stop" { script.playing = false }
            if held.name == "start" { script.playing = outcome == .healthy }
        }
        let reply = held.name == "stop" ? .init() : result(outcome, held.context)
        held.completion(reply)
        if use({ $0.repeats }) { held.completion(reply) }
    }
}

/// Counts the claims of a scripted provider.
final class ClaimLog: @unchecked Sendable {
    struct Log {
        var requested = 0
        var granted = 0
        var live = 0
        var peak = 0
        var ended: [Int] = []
        var expire: [@Sendable () -> Void] = []
        var grants = true
    }
    let log = Shared(Log())
    var provider: RecoveryExecutionLease.Provider {
        { [log] expired in
            let id = log.use { log -> Int? in
                log.requested += 1
                log.expire.append(expired)
                guard log.grants else { return nil }
                log.granted += 1
                log.live += 1
                log.peak = max(log.peak, log.live)
                return log.requested
            }
            guard let id else { return nil }
            return { log.use { $0.live -= 1; $0.ended.append(id) } }
        }
    }
    func checkBalanced() {
        log.use { log in
            check(log.live == 0 && log.ended.count == log.granted && Set(log.ended).count == log.ended.count,
                  "CLAIM_NOT_ENDED_EXACTLY_ONCE", "\(log.granted) granted, ended \(log.ended)")
            check(log.peak <= 1, "CLAIMS_OVERLAPPED")
        }
    }
}

@main struct AudioTests {
    @MainActor static let cases: [String: AudioCase] = {
        var all: [String: AudioCase] = [:]
        for (group, cases) in [("service", serviceCases), ("endpoint", endpointCases), ("lease", leaseCases),
                               ("progress", progressCases), ("facade", facadeCases)] {
            for (name, body) in cases { all["\(group)/\(name)"] = body }
        }
        return all
    }()

    /// Arguments: a case, the WAV file and possibly `legacy` or the number of a missing
    /// protection, or nothing to list the cases.
    @MainActor static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count >= 3, let test = cases[arguments[1]] else {
            for name in cases.keys.sorted() {
                print(name)
                // Only these reach the session API, and only the newer one answers later.
                let both = name.hasPrefix("facade/") || name.hasPrefix("endpoint/") && !name.contains("receipt")
                if both { print(name, "legacy") }
            }
            return check(arguments.count == 1, "FIXTURE_UNKNOWN_CASE", arguments.joined(separator: " "))
        }
        AudioSim.modern = !arguments.contains("legacy")
        AudioSim.without = Int(arguments.last!) ?? -1
        AudioSim.shared.use { $0.asset = URL(fileURLWithPath: arguments[2]) }
        await test()
        print("PASS \(arguments[1])")
    }
}
