import Dispatch
import Foundation

// The actual service and audio adapter on a simulated AVFAudio. Each case runs with
// the iOS 27 session API and again with the older one.

private let sim = AudioSim.shared
private let startCalls = ["asset", "session", "category-get", "mode-get", "options-get", "category-set", "alerts",
                          "disconnect", "activate", "player-init", "loops", "delegate", "prepare", "play", "playing-get",
                          "position-get", "clock-get", "duration-get", "rate-enabled-get", "rate-get", "buffer-get"]

@MainActor private func makeScreen(_ claims: ClaimLog = ClaimLog(), interval: Double = 0.5,
                                   warning: Double = 2, stalled: Double = 10, renewal: Double = 30) -> Screen {
    var policy = LoopAudioService.Policy()
    policy.interval = interval
    policy.warning = warning
    policy.stalled = stalled
    policy.renewal = renewal
    let service = LoopAudioService.tested(policy: policy, leaseProvider: claims.provider)
    service.observeAudioNotifications(BackgroundKeepAlive.audioNotifications,
                                      normalize: { BackgroundKeepAlive.audioEventValue($0) })
    return Screen(service)
}

/// Off is chosen while the named call runs; nothing may start or be read after it.
@MainActor private func off(at call: String) async {
    let claims = ClaimLog(), chosen = Shared(0)
    let screen = makeScreen(claims, interval: 0.005)
    let service = screen.service, owner = screen.owner
    sim.use { world in
        world.rateEnabled = call == "rate-get"
        // A session that already looks right lets the start read the mode and options as well.
        if ["mode-get", "options-get"].contains(call) { world.category = .playback }
        world.hook[call] = {
            service.setEnabled(false, owner: owner)
            chosen.use { $0 = sim.use { $0.calls.count } }
        }
    }
    screen.on()
    await until("CALL_NOT_REACHED") { chosen.use { $0 > 0 } }
    await screen.settle()
    check(!screen.shown.use { $0.contains { $0.text.hasPrefix("Playing") } }, "LATE_PLAYING_AFTER_OFF")
    let later = sim.use { $0.calls.dropFirst(chosen.use { $0 }) }
    check(later.allSatisfy { ["delegate", "stop", "session", "deactivate"].contains($0) }, "AUDIO_WORK_AFTER_OFF", "\(later)")
    if sim.count("activate") == 0 { check(sim.count("deactivate") == 0, "RELEASED_A_SESSION_THAT_WAS_NEVER_USED") }
    await screen.close()
    claims.checkBalanced()
}

/// The named call does not return. Nothing may pretend that it did.
@MainActor private func blocked(at call: String) async {
    let claims = ClaimLog(), releasing = ["stop", "deactivate"].contains(call)
    let screen = makeScreen(claims, interval: 0.005, warning: 0.05, stalled: 0.15)
    sim.use { world in
        world.rateEnabled = call == "rate-get"
        if ["mode-get", "options-get"].contains(call) { world.category = .playback }
    }
    if releasing { await screen.startPlaying() }
    sim.use { $0.hold = [call] }
    if releasing { screen.off() } else { screen.on() }
    await until("CALL_NOT_REACHED") { sim.use { $0.held == call } }
    let before = await screen.diagnostics()
    for _ in 0..<50 { screen.service.notify(.hint); await pause(0.001) }
    if !releasing { await until("LONG_WAIT_NOT_SHOWN") { screen.text == "Waiting for system audio completion" } }
    var seen = await screen.diagnostics()
    check(seen.operation == before.operation && seen.completedOperations == before.completedOperations, "RUNNING_CALL_WAS_GIVEN_UP")
    check(seen.step?.rawValue == call && seen.stepEnteredAt != nil && seen.stepReturnedAt == nil, "WRONG_STEP", "\(String(describing: seen.step))")
    check(sim.use { $0.running } == 1, "SECOND_CALL_BESIDE_A_RUNNING_ONE")
    // Queued, taken up, the answer of the session given and used, the call entered.
    let answered = AudioSim.modern && startCalls.drop { $0 != "player-init" }.contains(call)
    let stages = [seen.queuedAt, seen.enteredAt, seen.sessionResultAvailableAt, seen.sessionResultConsumedAt, seen.stepEnteredAt].compactMap { $0 }
    check(stages.count == (answered ? 5 : 3) && zip(stages, stages.dropFirst()).allSatisfy { $0 <= $1 } && seen.phaseAt! <= seen.stepEnteredAt!,
          "STAGE_TIMES", "\(seen)")
    screen.off()
    seen = await screen.diagnostics()
    check(seen.operation != nil && !seen.timerActive, "OFF_LEFT_A_TIMER")
    check(claims.log.use { $0.live } == 0, "OFF_KEPT_THE_EXECUTION_TIME")
    check(screen.text != "Off", "OFF_SHOWN_BEFORE_THE_CALL_RETURNED")
    sim.release.signal()
    await screen.close()
    claims.checkBalanced()
}

@MainActor private func failures(_ count: Int, interval: Double) async {
    let claims = ClaimLog()
    let screen = makeScreen(claims, interval: interval)
    sim.use { $0.reject["activate"] = count }
    screen.on()
    await until("FAILURES_NOT_RECOVERED") { screen.playing }
    check(sim.count("activate") == count + 1, "RETRY_COUNT", "\(sim.count("activate"))")
    check(claims.log.use { $0.requested } == 1, "RETRY_RENEWED_THE_CLAIM")
    // Once more after the first failure with a new player. The next time is half a minute away.
    let setups = count > 1 ? 2 : 1
    check(["category-set", "alerts", "disconnect"].allSatisfy { sim.count($0) == setups }, "RETRY_REPEATED_THE_CONFIGURATION")
    check(sim.count("play") == 1, "PLAYED_WITHOUT_AN_ACTIVE_SESSION")
    await screen.close()
    claims.checkBalanced()
}

@MainActor private func recovers(_ marker: String, created: Int, _ screen: Screen) async {
    await until(marker) { sim.use { $0.created == created && $0.playing } && screen.playing }
}

private let single: [String: AudioCase] = [
    "healthy": {
        let screen = makeScreen()
        await screen.startPlaying()
        sim.use { world in
            check(world.category == .playback && world.mode == .default && world.options == [.mixWithOthers], "SESSION_CONFIGURATION")
            check(world.typeHints == ["com.microsoft.waveform-audio"], "FILE_TYPE_HINT", "\(world.typeHints)")
        }
        for event in [LoopAudioService.Event.hint, .available, .resume] {
            for _ in 0..<1000 { screen.service.notify(event) }
        }
        await pause(0.8)
        check(["asset", "category-set", "alerts", "disconnect", "activate", "player-init", "prepare", "play"].allSatisfy { sim.count($0) == 1 },
              "HEALTHY_PLAYBACK_WAS_TOUCHED")
        check(screen.playing && !screen.shown.use { $0.contains { $0.detail.contains("cannot") || $0.detail.contains("suspect") } }, "HEALTHY_PLAYBACK_DOUBTED")
        await screen.close()
    },
    "failure-1": { await failures(1, interval: 0.005) },
    "failure-100": { await failures(100, interval: 0.005) },
    // Only the number of attempts matters here, so no time is spent between them.
    "failure-1000": { await failures(1000, interval: 0.000000001) },
    "preferences-refused": {
        let screen = makeScreen()
        sim.use { $0.reject = ["alerts": 1, "disconnect": 1] }
        await screen.startPlaying()
        check(sim.count("activate") == 1, "REFUSED_PREFERENCE_STOPPED_THE_START")
        await screen.close()
    },
    "category-failure": {
        let screen = makeScreen()
        let service = screen.service, owner = screen.owner
        sim.use { world in
            world.reject["category-set"] = 1
            world.hook["category-set"] = { service.setEnabled(false, owner: owner) }
        }
        screen.on()
        await until("CALL_NOT_REACHED") { sim.count("category-set") == 1 }
        await screen.close()
        check(sim.count("category-set") == 1 && sim.count("activate") == 0 && sim.count("deactivate") == 0, "RELEASED_A_SESSION_THAT_WAS_NEVER_USED")
    },
    "start-failures": {
        let screen = makeScreen(interval: 0.005)
        sim.use { $0.reject = ["category-set": 1, "player-init": 1, "prepare": 1, "play": 1] }
        await screen.startPlaying()
        check(sim.count("category-set") == 3 && sim.count("player-init") == 4 && sim.count("prepare") == 3 && sim.count("play") == 2, "FAILED_STEP_NOT_REPEATED")
        await screen.close()
    },
    "stopped-player": {
        let screen = makeScreen()
        await screen.startPlaying()
        sim.use { $0.playing = false }
        await recovers("STOPPED_PLAYER_NOT_RESUMED", created: 1, screen)
        check(sim.count("play") == 2 && sim.count("category-set") == 1, "STOPPED_PLAYER_WAS_RECONFIGURED")
        await screen.close()
    },
    "stops-right-after-play": {
        // A new or resumed player that does not keep playing is replaced by the next attempt.
        for resumed in [false, true] {
            let screen = makeScreen(), created = sim.use { $0.created }
            if resumed { await screen.startPlaying() }
            let stop: @Sendable () -> Void = { sim.use { $0.playing = false } }
            sim.use { $0.hook["prepare"] = { sim.use { $0.hook["playing-get"] = stop } } }
            if resumed { stop() } else { screen.on() }
            await recovers("STOPPED_START_NOT_REPLACED", created: created + 2, screen)
            await screen.close()
        }
    },
    "configuration-drift": {
        // Changed settings get a new player, also if the player has stopped as well.
        for stopped in [false, true] {
            let screen = makeScreen(), created = sim.use { $0.created }, setups = sim.count("category-set")
            await screen.startPlaying()
            sim.use { $0.options = [.duckOthers]; $0.playing = !stopped }
            await recovers("CHANGED_CONFIGURATION_NOT_REPAIRED", created: created + 2, screen)
            check(sim.count("category-set") == setups + 2, "CHANGED_CONFIGURATION_NOT_REPAIRED")
            await screen.close()
        }
    },
    "failure-before-reading-more": {
        // A known failure starts its recovery, with execution time, before anything else is read.
        for (drift, unread) in [("stopped", ["category-get", "position-get"]), ("category", ["mode-get", "position-get"]), ("mode", ["options-get", "position-get"])] {
            let claims = ClaimLog(), screen = makeScreen(claims)
            await screen.startPlaying()
            let requested = claims.log.use { $0.requested }
            let premature = Shared([String]())
            sim.use { world in
                world.hook["playing-get"] = {
                    sim.use { world in
                        if drift == "stopped" { world.playing = false }
                        if drift == "category" { world.category = .soloAmbient }
                        if drift == "mode" { world.mode = .moviePlayback }
                        for name in unread {
                            world.hook[name] = {
                                if claims.log.use({ $0.requested }) == requested { premature.use { $0.append(name) } }
                            }
                        }
                    }
                }
            }
            await until("KNOWN_FAILURE_NOT_REPAIRED") { claims.log.use { $0.requested } == requested + 1 && screen.playing && sim.use { $0.playing } }
            await screen.close()
            check(premature.use { $0.isEmpty }, "KNOWN_FAILURE_WAITED_FOR_MORE_READS", "\(drift): \(premature.use { $0 })")
        }
    },
    "route-changes": {
        let screen = makeScreen()
        await screen.startPlaying()
        for _ in 0..<128 { AudioSim.post(AVAudioSession.routeChangeNotification) }
        await pause(0.7)
        check(sim.count("player-init") == 1 && sim.count("activate") == 1 && screen.playing, "COMPATIBLE_ROUTE_RESTARTED_PLAYBACK")
        await screen.close()
    },
    "interruption": {
        // It is reported while nothing runs or during a check, and once more during the recovery
        // or right after it. The player and the session stay the same.
        let interrupt: @Sendable () -> Void = { sim.interrupt() }
        for (moment, plays) in [("alone", 2), ("position-get", 2), ("activate", 2), ("buffer-get", 3)] {
            let screen = makeScreen(interval: 5)
            await screen.startPlaying()
            let before = sim.use { $0.created }, setups = sim.count("category-set"), played = sim.count("play") - 1
            let began = AudioSim.now
            switch moment {
            case "position-get": sim.use { $0.hook[moment] = interrupt }
            case "activate": sim.use { $0.hook[moment] = interrupt }; interrupt()
            case "buffer-get": sim.use { $0.hook["play"] = { sim.use { $0.hook[moment] = interrupt } } }; interrupt()
            default: interrupt()
            }
            await until("INTERRUPTION_NOT_RECOVERED") { sim.count("play") >= played + plays && sim.use { $0.playing } && screen.playing }
            await pause(0.1)
            check(sim.use { $0.playing } && AudioSim.now - began < 2.5, "INTERRUPTION_WAITED_FOR_THE_INTERVAL", "\(moment) \(AudioSim.now - began)")
            check(sim.use { $0.created } == before && sim.count("category-set") == setups, "INTERRUPTED_PLAYER_WAS_REPLACED", moment)
            await screen.close()
        }
    },
    "interruption-end": {
        // Activation is refused until the end is announced, with or without the recommendation.
        for shouldResume in [true, false] {
            let screen = makeScreen(interval: 5)
            await screen.startPlaying()
            let attempts = sim.count("activate")
            sim.interrupt(refusesActivation: true)
            await until("NO_ATTEMPT_DURING_THE_INTERRUPTION") { sim.count("activate") > attempts && screen.text.hasPrefix("Waiting to resume:") }
            let ended = AudioSim.now
            sim.endInterruption(shouldResume: shouldResume)
            await until("INTERRUPTION_END_NOT_USED") { sim.use { $0.playing } && screen.playing }
            check(AudioSim.now - ended < 2.5, "INTERRUPTION_END_WAITED_FOR_THE_INTERVAL")
            await screen.close()
        }
    },
    "silent-interruption": {
        // No notification at all: the regular check finds it.
        let screen = makeScreen()
        await screen.startPlaying()
        sim.interrupt(posts: false)
        await until("UNREPORTED_STOP_NOT_RECOVERED") { sim.count("play") == 2 && sim.use { $0.playing } && screen.playing }
        await screen.close()
    },
    "media-reset": {
        let screen = makeScreen()
        await screen.startPlaying()
        sim.resetServices()
        await recovers("RESET_NOT_RECOVERED", created: 2, screen)
        check(sim.count("category-set") == 2 && sim.count("alerts") == 2, "RESET_SESSION_NOT_CONFIGURED_AGAIN")
        check(sim.count("asset") == 1, "RESET_READ_THE_FILE_AGAIN")
        screen.off()
        await screen.settle()
        sim.resetServices()
        await screen.startPlaying()
        check(sim.count("category-set") == 3, "RESET_WHILE_OFF_WAS_FORGOTTEN")
        await screen.close()
    },
    "unreported-reset": {
        // The stopped player is tried first, then a new one, then a new setup of the session as well.
        let screen = makeScreen()
        await screen.startPlaying()
        sim.resetServices(posts: false)
        await recovers("UNREPORTED_RESET_NOT_RECOVERED", created: 3, screen)
        check(sim.count("category-set") == 2, "SESSION_CONFIGURED_TOO_OFTEN")
        await screen.close()
    },
    "unreported-reset-in-a-call": {
        // The call alone uses every stage. What it changed without a word is repaired as soon as
        // its end is reported or the app is opened, and otherwise with the next regular setup.
        for end in ["reported", "app opened", "silent"] {
            let renewal = end == "silent" ? 1.0 : 30, screen = makeScreen(interval: 0.1, renewal: renewal)
            let setups = sim.count("category-set"), activations = sim.count("activate")
            await screen.startPlaying()
            let began = AudioSim.now
            sim.interrupt(refusesActivation: true)
            await until("CALL_DID_NOT_USE_EVERY_STAGE") { sim.count("category-set") >= setups + 2 && sim.count("activate") >= activations + 5 }
            sim.resetServices(posts: false)
            sim.use { $0.refusesActivation = false }
            if end == "reported" { sim.endInterruption() }
            if end == "app opened" { AudioSim.post(UIApplication.willEnterForegroundNotification) }
            await until("RESET_IN_A_CALL_NOT_RECOVERED") { sim.use { $0.playing } && screen.playing }
            check(sim.count("category-set") <= setups + 3 + Int((AudioSim.now - began) / renewal), "SESSION_CONFIGURED_TOO_OFTEN", end)
            await screen.close()
        }
    },
    "delegate": {
        let screen = makeScreen(), player = AVAudioPlayer.other
        await screen.startPlaying()
        // Only a player that failed to decode is replaced. The session stays as it is.
        for (plays, created, report) in [(2, 2, "error"), (3, 3, "failed"), (4, 3, "finished")] {
            await screen.keepPlaying { sim.count("buffer-get") }
            let delegate = sim.use { $0.delegates.last! }
            if report == "error" { delegate.audioPlayerDecodeErrorDidOccur(player, error: nil) }
            else { delegate.audioPlayerDidFinishPlaying(player, successfully: report == "finished") }
            // The text may still be the one of the playback before, so the next report waits for the end of the start.
            await until("PLAYER_REPORT_NOT_USED") {
                sim.count("play") == plays && sim.use { $0.playing } && screen.playing && screen.diagnosticsNow().operation == nil
            }
            check(sim.use { $0.created } == created && sim.count("category-set") == 1, "WRONG_STAGE", report)
        }
        // Reports of replaced players change nothing, also mixed with a current one.
        let stale = sim.use { $0.delegates.dropLast() }, current = sim.use { $0.delegates.last! }
        for _ in 0..<500 { for old in stale { old.audioPlayerDecodeErrorDidOccur(player, error: nil) } }
        await pause(0.7)
        check(sim.use { $0.created } == 3, "OLD_REPORT_REPLACED_THE_PLAYER")
        sim.use { $0.hold = ["position-get"] }
        await until("NO_REGULAR_CHECK") { sim.use { $0.held != nil } }
        current.audioPlayerDecodeErrorDidOccur(player, error: nil)
        current.audioPlayerDidFinishPlaying(player, successfully: true)
        for _ in 0..<500 { for old in stale { old.audioPlayerDidFinishPlaying(player, successfully: false) } }
        sim.release.signal()
        await recovers("CURRENT_REPORT_LOST", created: 4, screen)
        await pause(0.7)
        check(sim.use { $0.created } == 4, "OLD_REPORT_REPLACED_THE_PLAYER")
        // A resumed player gets a new identity too. The older API activates in one call,
        // so a report that came meanwhile is still waiting when the identity changes.
        for reportsMeanwhile in AudioSim.modern ? [false] : [false, true] {
            let plays = sim.count("play"), earlier = sim.use { $0.delegates.last! }
            sim.use { $0.playing = false; $0.hold = ["activate"] }
            await until("STOPPED_PLAYER_NOT_RESUMED") { sim.use { $0.held == "activate" } }
            if reportsMeanwhile { earlier.audioPlayerDecodeErrorDidOccur(player, error: nil) }
            sim.release.signal()
            await until("STOPPED_PLAYER_NOT_RESUMED") { sim.count("play") == plays + 1 && sim.use { $0.playing } && screen.playing }
            for _ in 0..<500 {
                earlier.audioPlayerDecodeErrorDidOccur(player, error: nil)
                earlier.audioPlayerDidFinishPlaying(player, successfully: true)
            }
            await pause(0.7)
            check(sim.use { $0.created } == 4 && sim.count("play") == plays + 1, "OLD_REPORT_REPLACED_A_RESUMED_PLAYER")
        }
        await screen.close()
    },
    "asset": {
        let valid = sim.use { $0.asset! }
        let damaged = FileManager.default.temporaryDirectory.appendingPathComponent("damaged-\(getpid()).wav")
        let bytes = try! Data(contentsOf: valid)
        var otherRate = bytes
        otherRate[25] = 0 // 64 frames per second.
        defer { try? FileManager.default.removeItem(at: damaged) }
        for (content, message) in [(nil, "missing"), (bytes.dropLast() + [1], "integrity"), (otherRate, "integrity"),
                                   (bytes + [0, 0], "integrity")] as [(Data?, String)] {
            let screen = makeScreen(interval: 0.01)
            if let content { try! content.write(to: damaged) }
            sim.use { $0.asset = content.map { _ in damaged } }
            let before = sim.count("asset")
            screen.on()
            await until("BAD_FILE_NOT_REPORTED") { screen.text.contains(message) }
            await pause(0.1)
            check(sim.count("asset") == before + 1 && sim.use { $0.created == 0 }, "BAD_FILE_IS_READ_AGAIN_AND_AGAIN")
            sim.use { $0.asset = valid }
            AudioSim.post(UIApplication.protectedDataDidBecomeAvailableNotification)
            await until("REPAIRED_FILE_NOT_USED") { screen.playing }
            await screen.close()
            sim.use { $0.created = 0 }
        }
    },
    "file-read-once": {
        let screen = makeScreen()
        await screen.startPlaying()
        screen.off()
        await screen.settle()
        sim.use { $0.asset = nil }
        await screen.startPlaying()
        check(sim.count("asset") == 1 && sim.use { $0.created } == 2, "VALIDATED_FILE_NOT_REUSED")
        await screen.close()
    },
    "release-failure": {
        let screen = makeScreen(interval: 0.01)
        await screen.startPlaying()
        sim.use { $0.reject["deactivate"] = 1 }
        screen.off()
        await until("FAILED_RELEASE_NOT_SHOWN") { screen.text.hasPrefix("Off; session release failed:") }
        for name in BackgroundKeepAlive.audioNotifications { AudioSim.post(name) }
        await pause(0.1)
        check(sim.count("deactivate") == 1, "OFF_WORKED_BY_ITSELF")
        screen.off()
        await until("REPEATED_OFF_DID_NOT_RELEASE") { sim.count("deactivate") == 2 && screen.text == "Off" }
        // On does not wait for a release that the system refuses.
        await screen.startPlaying()
        sim.use { $0.reject["deactivate"] = 1 }
        screen.off()
        await until("FAILED_RELEASE_NOT_SHOWN") { screen.text.hasPrefix("Off; session release failed:") }
        await screen.startPlaying()
        check(sim.count("deactivate") == 3, "REFUSED_RELEASE_HELD_UP_ON")
        await screen.close()
    },
    "still-player": {
        // It claims to play, but no player is connected to the output any more.
        let screen = makeScreen()
        await screen.startPlaying()
        await until("ADVANCING_POSITION_NOT_SHOWN") { screen.detail == "Playback position advancing" }
        sim.use { $0.stillAt = 0; $0.deviceClock = false }
        await until("STILL_PLAYER_NOT_REPORTED", timeout: 15) { screen.detail == "Playback progress is suspect" }
        await pause(1)
        check(screen.playing && sim.count("play") == 1, "SUSPICION_ALONE_RESTARTED_PLAYBACK")
        sim.interrupt()
        await until("CLEAR_FAILURE_NOT_RECOVERED") { sim.count("play") >= 2 && sim.use { $0.playing } && screen.playing }
        sim.use { $0.stillAt = nil; $0.deviceClock = true }
        await screen.close()
    }
]

/// Random choices, system events, refusals and delays, also from inside running calls.
/// Once the system works again, the last choice must hold.
@MainActor private func histories() async {
    let claims = ClaimLog(), screen = makeScreen(claims, interval: 0.01)
    let service = screen.service, owner = screen.owner
    await screen.startPlaying()
    let choice = Shared(true) // Its lock also orders the choices.
    let event: @Sendable (Int) -> Void = { kind in
        switch kind {
        case 0...4: choice.use { on in on = kind < 3; service.setEnabled(on, owner: owner) }
        case 5: sim.interrupt()
        case 6: sim.interrupt(refusesActivation: true)
        case 7: sim.endInterruption()
        case 8: sim.resetServices()
        case 9:
            sim.use { $0.servicesUp = false; $0.active = false; $0.playing = false }
            AudioSim.post(AVAudioSession.mediaServicesWereLostNotification)
        case 10: AudioSim.post(AVAudioSession.routeChangeNotification)
        case 11: AudioSim.post(UIApplication.willEnterForegroundNotification)
        default: sim.use { $0.delegates.last }?.audioPlayerDecodeErrorDidOccur(.other, error: nil)
        }
    }
    var state: UInt64 = 1
    func random(_ limit: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int(state >> 33) % limit
    }
    for round in 0..<200 {
        let calls = startCalls.filter { $0 != "asset" }
        let (nested, refused, slow) = (calls[random(calls.count)], calls[random(calls.count)], calls[random(calls.count)])
        let (kind, refusals, delay) = (random(13), random(3), Double(random(4)) / 1000)
        sim.use { world in
            world.hook = [nested: { event(kind) }]
            world.reject = [refused: refusals]
            world.delay = [slow: delay]
        }
        for _ in 0...random(5) {
            event(random(13))
            if random(2) == 0 { await pause(Double(random(4)) / 1000) }
        }
        let end = AudioSim.now + 10
        while true {
            let repaired = sim.use { world -> Bool in
                world.hook = [:]; world.reject = [:]; world.delay = [:]; world.refusesActivation = false
                return world.servicesUp
            }
            if !repaired { sim.resetServices() }
            let idle = await screen.diagnostics().operation == nil, on = choice.use { $0 }
            if idle && repaired && (on ? screen.playing && sim.use { $0.playing } : screen.ended && sim.use { !$0.playing && !$0.active }) { break }
            check(AudioSim.now < end, "LAST_CHOICE_LOST", "round \(round) \(on) \(screen.text)")
            await pause(0.001)
        }
    }
    await screen.close()
    claims.checkBalanced()
}

// Only the iOS 27 API answers a session request later. The older API runs no such case.
private let receipts: [String: AudioCase] = [
    "receipt-off-on": {
        let screen = makeScreen()
        sim.use { $0.holdReceipt = ["activate"] }
        screen.on()
        await until("NO_REQUEST") { sim.use { !$0.receipts.isEmpty } }
        var seen = await screen.diagnostics()
        while seen.stepReturnedAt == nil { await pause(0.001); seen = await screen.diagnostics() }
        check(seen.step == .activate && seen.sessionResultAvailableAt == nil && seen.resultAvailableAt == nil, "ANSWER_INVENTED")
        screen.off()
        screen.on()
        await pause(0.05)
        check(sim.count("activate") == 1 && sim.count("deactivate") == 0, "NEXT_REQUEST_BEFORE_THE_ANSWER")
        sim.deliver()
        await until("LATEST_ON_WAS_LOST") { screen.playing }
        check(sim.count("activate") == 2 && sim.count("deactivate") == 1, "RELEASE_BARRIER_LOST")
        await screen.close()
    },
    "receipt-after-deactivation": {
        let screen = makeScreen()
        await screen.startPlaying()
        sim.use { $0.holdReceipt = ["deactivate"] }
        screen.off()
        await until("NO_REQUEST") { sim.use { !$0.receipts.isEmpty } }
        screen.on()
        await pause(0.05)
        check(sim.count("activate") == 1, "ACTIVATED_BEFORE_THE_RELEASE_ENDED")
        sim.deliver()
        await until("ON_AFTER_THE_RELEASE_WAS_LOST") { sim.count("activate") == 2 && screen.playing }
        await screen.close()
    },
    "receipt-twice": {
        let screen = makeScreen()
        sim.use { $0.repeatReceipt = true }
        await screen.startPlaying()
        check(sim.count("player-init") == 1 && sim.count("play") == 1, "REPEATED_ANSWER_STARTED_AGAIN")
        sim.use { $0.holdReceipt = ["deactivate"] }
        screen.off()
        await until("NO_REQUEST") { sim.use { !$0.receipts.isEmpty } }
        await pause(0.05)
        check(!screen.ended, "REPEATED_ANSWER_ENDED_THE_RELEASE", screen.text)
        sim.deliver()
        await screen.close()
    },
    "receipt-after-release": {
        var service: LoopAudioService? = LoopAudioService.tested()
        let owner = service!.register { _ in }
        sim.use { $0.holdReceipt = ["activate"] }
        service!.setEnabled(true, owner: owner)
        await until("NO_REQUEST") { sim.use { !$0.receipts.isEmpty } }
        service!.unregister(owner)
        service = nil
        sim.deliver()
        await until("RELEASED_SERVICE_KEPT_THE_SESSION") { sim.count("deactivate") == 1 && sim.use { !$0.active } }
        check(sim.use { $0.created } == 0, "RELEASED_SERVICE_CREATED_A_PLAYER")
    }
]

let endpointCases: [String: AudioCase] = {
    var cases = single.merging(receipts) { first, _ in first }
    cases["histories"] = { await histories() }
    for call in startCalls {
        cases["off-at-\(call)"] = { await off(at: call) }
        cases["blocked-\(call)"] = { await blocked(at: call) }
    }
    for call in ["stop", "deactivate"] { cases["blocked-\(call)"] = { await blocked(at: call) } }
    return cases
}()
