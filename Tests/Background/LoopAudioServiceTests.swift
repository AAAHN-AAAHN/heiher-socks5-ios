import Dispatch
import Foundation

// Policy of the control queue: what follows an intent, a signal or a result.
// "At once" is told from "one interval later" with a long interval, and a kept
// interval with a lower bound, so the load of the machine does not decide a case.

@MainActor private func makeScreen(_ endpoint: ScriptedEndpoint, _ claims: ClaimLog = ClaimLog(), interval: Double = 0.5,
                                   warning: Double = 2, stalled: Double = 10, rebuilds: Bool = false) -> Screen {
    var policy = LoopAudioService.Policy()
    policy.interval = interval
    policy.warning = warning
    policy.stalled = stalled
    policy.speculativeRecoveryCertified = rebuilds
    return Screen(LoopAudioService(policy: policy, leaseProvider: claims.provider) { _, _ in endpoint })
}

/// Sends a signal again and again from another thread until the test ends it.
private final class Flood: Sendable {
    private let running = Shared(true)
    private let done = DispatchSemaphore(value: 0)
    init(every seconds: Double, _ signal: @escaping @Sendable () -> Void) {
        Thread.detachNewThread { [running, done] in
            while running.use({ $0 }) { signal(); Thread.sleep(forTimeInterval: seconds) }
            done.signal()
        }
    }
    func end() { running.use { $0 = false }; done.wait() }
}

/// Occupies the control queue until the returned call.
@MainActor private func holdControl(_ screen: Screen) -> () -> Void {
    let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
    screen.service.diagnostics { _ in entered.signal(); gate.wait() }
    entered.wait()
    return { gate.signal() }
}

private func checkSpacing(_ times: [Double], _ interval: Double, _ marker: String) {
    for (earlier, later) in zip(times, times.dropFirst()) {
        check(later - earlier >= interval, marker, "\(later - earlier)")
    }
}

/// At most `burst` starts in a row come before the interval is over. Two intervals without
/// a signal end the row; 1.5 between the starts leaves room for signals that come late.
private func checkPacing(_ times: [Double], _ interval: Double, _ marker: String) {
    var early = 0
    for (earlier, later) in zip(times, times.dropFirst()) {
        if later - earlier >= 1.5 * interval { early = 0 } else if later - earlier < interval { early += 1 }
        check(early <= LoopAudioService.Policy().burst, marker, "\(times.map { $0 - times[0] })")
    }
}

private let waiting = "Waiting for the audio worker"

let serviceCases: [String: AudioCase] = [
    // MARK: Normal playback and failures
    "healthy-hints": {
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        await screen.startPlaying()
        await until("NO_REGULAR_CHECK") { endpoint.count("inspect") > 3 }
        check(screen.shown.use { zip($0, $0.dropFirst()).allSatisfy { $0 != $1 } }, "UNCHANGED_STATE_SENT_TO_THE_SCREEN")
        // From here on a state may give way to a newer one before it reaches the screen.
        let before = endpoint.count("inspect"), began = AudioSim.now
        for event in [LoopAudioService.Event.hint, .routeChanged, .available, .resume] {
            for _ in 0..<1000 { screen.service.notify(event) }
        }
        await pause(0.3)
        check(endpoint.count("start") == 1, "HEALTHY_PLAYBACK_WAS_RESTARTED")
        // Three kinds of signals beside the regular checks.
        let checks = endpoint.count("inspect") - before, allowed = 3 * LoopAudioService.Policy().burst + 1 + Int((AudioSim.now - began) / 0.5)
        check(checks <= allowed, "HINT_FLOOD_MULTIPLIED_CHECKS", "\(checks)")
        await until("ADVANCING_POSITION_NOT_SHOWN") { screen.detail == "Playback position advancing" }
        await screen.close(endpoint)
    },
    "finite-failure": {
        // One claim for the whole episode, whether the system grants it or not.
        for granted in [true, false] {
            let endpoint = ScriptedEndpoint(), claims = ClaimLog()
            claims.log.use { $0.grants = granted }
            let screen = makeScreen(endpoint, claims, interval: 0.002)
            endpoint.use { $0.failures = 130 }
            await screen.startPlaying()
            check(endpoint.count("start") == 131, "RETRY_COUNT", "\(endpoint.count("start"))")
            claims.log.use { check($0.requested == 1 && $0.ended == (granted ? [1] : []), "EPISODE_CLAIM_NOT_ENDED_BY_PLAYBACK") }
            check(endpoint.use { $0.log.dropFirst().filter { $0.name == "start" }.allSatisfy(\.rebuild) },
                  "FAILED_START_REUSED_ITS_PLAYER")
            await screen.close(endpoint)
            claims.checkBalanced()
        }
    },
    "stages": {
        // The same player first, then a new one, and once a new setup of the session as well.
        // Off ends the failure too, so the next On, which has no player, begins with the new one.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint, interval: 0.002)
        let offAndOn: [(@MainActor () async -> Void)?] = [
            nil, nil, { screen.off(); await screen.settle(); screen.on() }, { screen.off(); screen.on() }]
        await screen.startPlaying()
        for again in offAndOn {
            await screen.keepPlaying { endpoint.count("inspect") }
            var first = endpoint.use { script in
                script.failures = .max
                script.playing = false
                return script.log.count
            }
            func steps() -> [Int] {
                endpoint.use { script in
                    let epoch = script.log[first - 1].epoch
                    return script.log[first...].filter { $0.name == "start" }.map { ($0.rebuild ? 1 : 0) + 2 * Int($0.epoch - epoch) }
                }
            }
            await until("FAILURE_NOT_REPEATED") { steps().count > 8 }
            check(steps().prefix(8) == [0, 1, 3, 3, 3, 3, 3, 3], "WRONG_ORDER_OF_THE_STAGES", "\(steps())")
            if let again {
                let releases = endpoint.count("stop")
                await again()
                await until("NO_RELEASE") { endpoint.count("stop") > releases }
                first = endpoint.use { $0.log.lastIndex { $0.name == "stop" }! } + 1
                await until("FAILURE_NOT_REPEATED") { steps().count > 7 }
                check(steps().prefix(7) == [1, 3, 3, 3, 3, 3, 3], "OFF_KEPT_THE_FAILURE", "\(steps())")
            }
            endpoint.use { $0.failures = 0 }
            await until("FAILURE_NOT_RECOVERED") { screen.playing }
        }
        await screen.close(endpoint)
    },
    "early-look": {
        // iOS 27 reports each activation, so a check follows soon. What it finds need not last.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        let service = screen.service
        await screen.startPlaying()
        await screen.keepPlaying { endpoint.count("inspect") }
        endpoint.use { $0.onStart = { service.notify(.hint) } }
        for _ in 0...LoopAudioService.Policy().burst {
            let starts = endpoint.count("start"), looks = endpoint.count("inspect")
            endpoint.use { $0.playing = false }
            service.notify(.interrupted)
            await until("STOPPED_PLAYER_NOT_RESUMED") {
                endpoint.count("start") > starts && endpoint.count("inspect") > looks && screen.diagnosticsNow().operation == nil && screen.playing
            }
        }
        let steps = endpoint.use { $0.log.filter { $0.name == "start" }.dropFirst().map(\.rebuild) }
        check(steps == [false, false, false, true], "EARLY_LOOK_ENDED_THE_FAILURE", "\(steps)")
        await screen.close(endpoint)
    },
    "short-playback": {
        // Each start works, but playback soon ends again, with or without a report. The same player
        // gets `burst` tries, then a new one follows, and then the session is set up again as well.
        let burst = LoopAudioService.Policy().burst
        for event in [nil, LoopAudioService.Event.interrupted, .decoderFailed] {
            let endpoint = ScriptedEndpoint()
            let screen = makeScreen(endpoint, interval: 0.1)
            let service = screen.service
            await screen.startPlaying()
            await screen.keepPlaying { endpoint.count("inspect") }
            let stop: @Sendable () -> Void = { [endpoint] in
                endpoint.use { $0.playing = false }
                if let event { service.notify(event) }
            }
            endpoint.use { $0.onStart = stop }
            stop()
            await until("SHORT_PLAYBACK_NOT_RESTARTED") { endpoint.count("start") > burst + 4 }
            endpoint.use { $0.onStart = nil }
            await until("NOT_PLAYING_AFTER_SHORT_PLAYBACK") { endpoint.use { $0.playing } && screen.playing }
            let steps = endpoint.use { $0.log.filter { $0.name == "start" }.dropFirst().map { ($0.rebuild ? 1 : 0) + 2 * Int($0.epoch) } }
            check(Array(steps.prefix(burst + 4)) == Array(repeating: event == .decoderFailed ? 1 : 0, count: burst) + [1, 3, 3, 3],
                  "WRONG_ORDER_OF_THE_STAGES", "\(String(describing: event)) \(steps)")
            // Playback that lasts ends all of that.
            await screen.keepPlaying { endpoint.count("inspect") }
            let before = endpoint.count("start")
            endpoint.use { $0.playing = false }
            await until("STOPPED_PLAYER_NOT_RESUMED") { endpoint.count("start") > before }
            check(endpoint.use { $0.log.last { $0.name == "start" }.map { !$0.rebuild && $0.epoch == 1 } } == true, "STOPPED_PLAYER_WAS_RECREATED")
            await screen.close(endpoint)
        }
    },
    "stopped-player": {
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        await screen.startPlaying()
        endpoint.use { $0.playing = false }
        await until("STOPPED_PLAYER_NOT_RESUMED") { endpoint.count("start") == 2 }
        check(endpoint.use { $0.log.last { $0.name == "start" }?.rebuild == false }, "STOPPED_PLAYER_WAS_RECREATED")
        await screen.close(endpoint)
    },
    "stop-between-start-and-check": {
        // A regular check may restart at once although the start before it succeeded.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint, interval: 5)
        await screen.startPlaying()
        endpoint.use { $0.hold = ["inspect"] }
        await until("NO_REGULAR_CHECK") { endpoint.waiting == "inspect" }
        endpoint.use { $0.hold = ["start"] }
        let returned = AudioSim.now
        endpoint.reply(.misconfigured)
        await until("MISCONFIGURATION_NOT_REPAIRED") { endpoint.waiting == "start" }
        check(endpoint.times("start").last! - returned < 2, "FIRST_OBSERVED_STOP_WAITED")
        check(endpoint.use { $0.log.last?.rebuild == true }, "MISCONFIGURED_PLAYER_WAS_REUSED")
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        await screen.close(endpoint)
    },
    "duplicate-completion": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.repeats = true }
        let screen = makeScreen(endpoint)
        await screen.startPlaying()
        await pause(0.05)
        check(endpoint.count("start") == 1, "DUPLICATE_COMPLETION_STARTED_AGAIN")
        // The first answer to a release begins the next start, which the second one must not end.
        endpoint.use { $0.hold = ["stop"] }
        screen.off()
        screen.on()
        await until("NO_RELEASE") { endpoint.waiting == "stop" }
        let release = holdControl(screen)
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        release()
        await until("LATEST_ON_WAS_LOST") { endpoint.count("start") >= 2 && screen.playing }
        await pause(0.05)
        check(endpoint.count("start") == 2, "DUPLICATE_COMPLETION_STARTED_AGAIN")
        await screen.close(endpoint)
    },
    "main-thread-busy": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.failures = 100 }
        let screen = makeScreen(endpoint)
        screen.on()
        await until("NO_START") { endpoint.count("start") >= 1 }
        let shown = screen.shown.use { $0.count }
        block(1.8)
        let starts = endpoint.times("start")
        check(starts.count >= 3, "TIMER_DEPENDS_ON_THE_MAIN_THREAD", "\(starts.count)")
        checkSpacing(starts, 0.5, "RETRY_CAME_EARLY")
        let release = holdControl(screen) // Nothing newer can be reported yet.
        await pause(0.01)
        check(screen.shown.use { $0.count } == shown + 1, "STATES_QUEUED_UP_ON_THE_MAIN_THREAD")
        release()
        await screen.close(endpoint)
    },
    "diagnostics": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.failures = 60; $0.error = String(repeating: "x", count: 1000) }
        let screen = makeScreen(endpoint, interval: 0.002)
        await screen.startPlaying()
        let seen = await screen.diagnostics()
        check(seen.records.count == 64, "EVENT_RING_SIZE", "\(seen.records.count)")
        check(seen.records.allSatisfy { $0.count <= 384 } && screen.shown.use { $0.allSatisfy { $0.text.count < 300 } }, "ENDLESS_ERROR_TEXT")
        // The next result is consumed while the main thread is busy, so the screen lags behind.
        var late: LoopAudioService.Diagnostics, shown: LoopAudioService.Diagnostics, freed: Double
        repeat {
            let starts = endpoint.count("start")
            screen.service.notify(.interrupted)
            repeat { block(0.001); late = screen.diagnosticsNow() } while endpoint.count("start") == starts || late.operation != nil
            check(late.resultAvailableAt! >= late.enteredAt! && late.resultConsumedAt! >= late.resultAvailableAt!, "STAGE_TIMES_OUT_OF_ORDER")
            check(late.stateDeliveredAt == nil, "SCREEN_TIME_BEFORE_THE_SCREEN_CHANGED")
            freed = AudioSim.now
            await pause(0.001) // The waiting state is delivered first.
            shown = screen.diagnosticsNow()
            // A check that began meanwhile has a record of its own.
        } while shown.operation != nil || shown.completedOperations != late.completedOperations
        check(shown.stateDeliveredAt.map { $0 >= freed } == true, "SCREEN_TIME_MISSING")
        await screen.close(endpoint)
    },
    "queues": {
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        let qualities = screen.service.testQueueQualities
        check(qualities == [.userInitiated, .userInitiated], "QUEUE_QUALITY_OF_SERVICE", "\(qualities)")
        await screen.close(endpoint)
    },

    // MARK: Unfinished work
    "storm": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint)
        screen.on()
        await until("NO_START") { endpoint.waiting == "start" }
        let release = holdControl(screen)
        for index in 0..<100_000 { screen.service.notify(index % 17 == 0 ? .interrupted : .available) }
        check(!screen.service.testSignalNeedsBlock, "SIGNALS_QUEUED_UP")
        release()
        _ = await screen.diagnostics()
        check(endpoint.names == ["start"], "STORM_STARTED_MORE_WORK")
        endpoint.use { $0.hold = [] }
        screen.off()
        endpoint.reply(.healthy)
        await screen.close(endpoint)
        check(endpoint.names == ["start", "stop"], "OFF_AFTER_STORM", "\(endpoint.names)")
    },
    "wait-without-signals": {
        // Only the timer looks at a call that does not return.
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint, interval: 0.05, warning: 0.2, stalled: 1)
        screen.on()
        await until("DELAY_NOT_SHOWN") { screen.text == "Audio transition delayed" }
        await until("LONG_WAIT_NOT_SHOWN") { screen.text == "Waiting for system audio completion" }
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        await screen.close(endpoint)
    },
    "off-before-start": {
        let endpoint = ScriptedEndpoint(), claims = ClaimLog()
        let screen = makeScreen(endpoint, claims)
        let release = holdControl(screen)
        screen.on()
        screen.off()
        release()
        await screen.close(endpoint)
        check(endpoint.count("start") == 0 && claims.log.use { $0.requested } == 0, "START_AFTER_OFF")
    },
    "pending-off-on": {
        let endpoint = ScriptedEndpoint(), claims = ClaimLog()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint, claims)
        screen.on()
        await until("NO_START") { endpoint.waiting == "start" }
        screen.off()
        check(endpoint.revoked, "OFF_DID_NOT_REVOKE_THE_START")
        _ = await screen.diagnostics() // Off has been taken in.
        screen.on()
        check(endpoint.revoked, "NEWER_ON_REVIVED_THE_OLD_START")
        await until("ON_DOES_NOT_SHOW_THAT_IT_WAITS") { screen.text == waiting }
        await pause(0.1) // Long enough for a request that should not come.
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        await until("LATEST_ON_WAS_LOST") { screen.playing }
        check(endpoint.names.filter { $0 != "inspect" } == ["start", "stop", "start"], "RELEASE_BARRIER_LOST", "\(endpoint.names)")
        await screen.close(endpoint)
        check(claims.log.use { $0.requested } == 2, "CLAIM_WHILE_ON_WAITS")
        claims.checkBalanced()
    },
    "pending-release": {
        // The old release still runs: On waits for it, says so and keeps looking.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint, interval: 0.05, warning: 0.3, stalled: 0.7)
        await screen.startPlaying()
        endpoint.use { $0.hold = ["stop"] }
        screen.off()
        await until("NO_RELEASE") { endpoint.waiting == "stop" }
        screen.on()
        let accepted = AudioSim.now
        await until("ON_DOES_NOT_SHOW_THAT_IT_WAITS") { screen.text == waiting || screen.text == "Audio transition delayed" }
        await until("DELAY_NOT_SHOWN") { screen.text == "Audio transition delayed" }
        check(screen.detail == "Releasing audio session", "DELAYED_PHASE_NOT_NAMED", screen.detail)
        await until("LONG_WAIT_NOT_SHOWN") { screen.text == "Waiting for system audio completion" }
        check(AudioSim.now - accepted >= 0.3, "WAITING_TEXT_CAME_EARLY")
        let seen = await screen.diagnostics()
        check(seen.timerActive, "ON_DOES_NOT_WATCH_THE_OLD_RELEASE")
        check(endpoint.count("start") == 1, "STARTED_BEFORE_THE_RELEASE_RETURNED")
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        await until("ON_AFTER_THE_RELEASE_WAS_LOST") { screen.playing && endpoint.count("start") == 2 }
        await screen.close(endpoint)
    },
    "pending-inspection-off": {
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        await screen.startPlaying()
        endpoint.use { $0.hold = ["inspect"] }
        await until("NO_REGULAR_CHECK") { endpoint.waiting == "inspect" }
        let before = screen.shown.use { $0.count }
        screen.off()
        let seen = await screen.diagnostics()
        check(!seen.timerActive && seen.operation != nil, "OFF_LEFT_A_TIMER")
        endpoint.reply(.healthy)
        await screen.close(endpoint)
        check(screen.shown.use { $0.dropFirst(before).allSatisfy { $0.text.hasPrefix("Off") } }, "LATE_PLAYING_AFTER_OFF")
    },
    "pending-reset": {
        let endpoint = ScriptedEndpoint(), claims = ClaimLog()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint, claims, interval: 5)
        screen.on()
        await until("NO_START") { endpoint.waiting == "start" }
        for _ in 0..<128 { screen.service.notify(.mediaReset) }
        await until("RESET_DID_NOT_REVOKE_THE_START") { endpoint.revoked }
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy) // Made with resources that no longer exist.
        await until("RESET_NOT_RECOVERED") { screen.playing }
        let starts = endpoint.use { $0.log.filter { $0.name == "start" } }
        check(starts.count == 2 && starts[1].rebuild && starts[1].epoch > starts[0].epoch, "RESULT_FROM_LOST_RESOURCES_ACCEPTED")
        check(starts[1].at - starts[0].at < 4, "RESET_WAITED_FOR_THE_INTERVAL")
        check(claims.log.use { $0.requested } == 1, "ONE_EPISODE_TWO_CLAIMS")
        await screen.close(endpoint)
        claims.checkBalanced()
    },
    "reset-with-the-result": {
        // Both reach the control queue together, and the result was made with lost resources.
        let endpoint = ScriptedEndpoint(), claims = ClaimLog()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint, claims)
        screen.on()
        await until("NO_START") { endpoint.waiting == "start" }
        let release = holdControl(screen)
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        screen.service.notify(.mediaReset)
        release()
        await until("RESET_NOT_RECOVERED") { endpoint.count("start") == 2 && screen.playing }
        check(claims.log.use { $0.requested } == 1, "RESULT_FROM_LOST_RESOURCES_ENDED_THE_EPISODE")
        await screen.close(endpoint)
        claims.checkBalanced()
    },
    "pending-owner": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.hold = ["start"] }
        let first = makeScreen(endpoint)
        first.on()
        await until("NO_START") { endpoint.waiting == "start" }
        let second = Screen(first.service)
        second.on()
        first.service.unregister(first.owner)
        endpoint.reply(.healthy)
        await until("NEW_OWNER_LOST_THE_START") { second.playing }
        check(endpoint.count("stop") == 0 && endpoint.count("start") == 1, "OLD_OWNER_STOPPED_THE_NEW_ONE")
        await second.close(endpoint)
    },
    "late-publication": {
        // Playing was reported, but a newer Off and On came before the screen could show it.
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint)
        screen.on()
        await until("NO_START") { endpoint.waiting == "start" && screen.text == "Activating audio session" }
        endpoint.reply(.healthy)
        while screen.diagnosticsNow().operation != nil { block(0.001) } // The main thread stays busy.
        let release = holdControl(screen) // Nothing newer can be reported yet.
        screen.off()
        screen.on()
        let before = screen.shown.use { $0.count }
        await until("STATE_NOT_SHOWN") { screen.shown.use { $0.count } > before }
        check(!screen.shown.use { $0[before].text.hasPrefix("Playing") }, "PLAYING_OF_AN_OLDER_CHOICE_SHOWN")
        release()
        await until("NO_START") { endpoint.waiting == "start" }
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        await until("LATEST_ON_WAS_LOST") { screen.playing }
        await screen.close(endpoint)
    },
    "late-publication-after-off": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint)
        screen.on()
        await until("NO_START") { endpoint.waiting == "start" && screen.text == "Activating audio session" }
        endpoint.reply(.healthy)
        while screen.diagnosticsNow().operation != nil { block(0.001) } // The main thread stays busy.
        let release = holdControl(screen) // Nothing newer can be reported yet.
        screen.off()
        let before = screen.shown.use { $0.count }
        await until("STATE_NOT_SHOWN") { screen.shown.use { $0.count } > before }
        check(screen.shown.use { $0[before].text } == "Off \u{2014} stopping", "PLAYING_SHOWN_AFTER_OFF", screen.text)
        release()
        await screen.close(endpoint)
    },
    "released-service": {
        // A pending system call may outlive everything that used the service.
        let endpoint = ScriptedEndpoint()
        let factory = Shared<ScriptedEndpoint?>(endpoint)
        endpoint.use { $0.hold = ["start"] }
        var service: LoopAudioService? = LoopAudioService { _, _ in factory.use { $0! } }
        let owner = service!.register { _ in }
        service!.setEnabled(true, owner: owner)
        await until("NO_START") { endpoint.waiting == "start" }
        service!.unregister(owner)
        service = nil
        endpoint.reply(.healthy)
        await until("RELEASED_SERVICE_LEFT_PLAYBACK") { endpoint.names == ["start", "stop"] && endpoint.use { !$0.playing } }
    },
    "toggles": {
        // Every accepted Off releases audio before the next start, whatever runs in between.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint, interval: 0.001)
        await screen.startPlaying()
        let service = screen.service
        let flood = Flood(every: 0.0002) { service.notify(.routeChanged) }
        for round in 1...300 {
            screen.off()
            screen.on()
            await until("RELEASE_BARRIER_LOST") { endpoint.count("stop") == round && endpoint.count("start") > round }
        }
        flood.end()
        await screen.close(endpoint)
    },
    "off-ignores-signals": {
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        await screen.startPlaying()
        screen.off()
        await screen.settle()
        let before = endpoint.names.count
        // Asked before the signals, so that it is answered before anything they have queued.
        let release = holdControl(screen), seen = Shared<LoopAudioService.Diagnostics?>(nil)
        screen.service.diagnostics { answer in seen.use { $0 = answer } }
        for event in [LoopAudioService.Event.hint, .available, .resume, .interrupted, .mediaLost, .mediaReset, .routeChanged, .decoderFailed] {
            screen.service.notify(event)
        }
        release()
        await until("NO_ANSWER") { seen.use { $0 != nil } }
        check(seen.use { $0!.scheduledIngress == 0 && !$0!.timerActive } && endpoint.names.count == before, "SIGNAL_WORKED_WHILE_OFF")
        let epoch = endpoint.use { $0.log.last { $0.name == "start" }!.epoch }
        await screen.startPlaying()
        check(endpoint.use { $0.log.last { $0.name == "start" }!.epoch } > epoch, "RESET_WHILE_OFF_WAS_FORGOTTEN")
        await screen.close(endpoint)
    },

    // MARK: Signals and pacing
    "stop-during-start": {
        // It is the stop that the start repairs, reported once more, or a newer one. Only a look
        // at the player tells, and the failure is not over before it.
        for stopped in [false, true] {
            let endpoint = ScriptedEndpoint(), claims = ClaimLog()
            let screen = makeScreen(endpoint, claims, interval: 5)
            await screen.startPlaying()
            endpoint.use { $0.hold = ["start"] }
            screen.service.notify(.interrupted)
            await until("STOP_NOT_RECOVERED") { endpoint.waiting == "start" }
            screen.service.notify(.interrupted)
            await until("STOP_NOT_SHOWN") { screen.text == "Waiting to resume audio" }
            check(!endpoint.revoked, "SECOND_REPORT_REVOKED_THE_RECOVERY")
            endpoint.use { $0.hold = ["inspect"] }
            endpoint.reply(.healthy)
            await until("NO_LOOK_AFTER_THE_START") { endpoint.waiting == "inspect" }
            check(claims.log.use { $0.requested == 2 && $0.live == 1 }, "CLAIM_ENDED_BEFORE_THE_LOOK")
            let returned = AudioSim.now
            endpoint.use { $0.hold = [] }
            endpoint.reply(stopped ? .stopped : .healthy)
            await until("STOP_DURING_START_NOT_RECOVERED") { endpoint.count("start") == (stopped ? 3 : 2) && claims.log.use { $0.live == 0 } && screen.playing }
            check(!stopped || endpoint.times("start").last! - returned < 2, "STOP_DURING_START_WAITED_FOR_THE_INTERVAL")
            check(endpoint.use { $0.log.allSatisfy { !$0.rebuild && $0.epoch == 0 } }, "STOPPED_PLAYER_WAS_RECREATED")
            await screen.close(endpoint)
            check(claims.log.use { $0.requested } == 2, "ONE_EPISODE_TWO_CLAIMS")
            claims.checkBalanced()
        }
    },
    "stop-during-check": {
        // What the check finds is older than the report. Execution time is requested before it
        // returns, since iOS may suspend the app meanwhile.
        for event in [LoopAudioService.Event.interrupted, .decoderFailed, .mediaLost, .mediaReset] {
            let endpoint = ScriptedEndpoint(), claims = ClaimLog(), lost = event == .mediaLost || event == .mediaReset
            let screen = makeScreen(endpoint, claims, interval: 5)
            await screen.startPlaying()
            endpoint.use { $0.hold = ["inspect"] }
            await until("NO_REGULAR_CHECK") { endpoint.waiting == "inspect" }
            // A signal that reports no stop needs no execution time.
            screen.service.notify(.hint)
            await pause(0.1)
            check(claims.log.use { $0.requested == 1 && $0.live == 0 }, "CLAIM_DURING_HEALTHY_PLAYBACK")
            screen.service.notify(event)
            await until("STOP_NOT_SHOWN") { screen.text == "Waiting to resume audio" }
            await until("NO_CLAIM_WHILE_A_CALL_RUNS") { claims.log.use { $0.requested } == 2 }
            check(endpoint.revoked == lost, "WRONG_CHECK_REVOKED", "\(event)")
            let returned = AudioSim.now
            endpoint.use { $0.hold = [] }
            endpoint.reply(.healthy)
            await until("STOP_DURING_CHECK_NOT_RECOVERED") { endpoint.count("start") == 2 && screen.playing }
            let starts = endpoint.use { $0.log.filter { $0.name == "start" } }
            check(starts[1].at - returned < 2, "STOP_DURING_CHECK_WAITED_FOR_THE_INTERVAL")
            check(starts[1].rebuild == (event != .interrupted) && (starts[1].epoch > starts[0].epoch) == lost, "WRONG_STAGE", "\(event)")
            await screen.close(endpoint)
            check(claims.log.use { $0.requested } == 2, "ONE_EPISODE_TWO_CLAIMS")
            claims.checkBalanced()
        }
    },
    "stops-in-a-row": {
        // Playback restarts at once `burst` times, whether a stop is reported during the start
        // before it, later, or together with the word that audio may continue. After that a
        // report only leads to a look at the player.
        let burst = LoopAudioService.Policy().burst
        for moment in ["during the start", "later", "together with the end"] {
            let endpoint = ScriptedEndpoint()
            let screen = makeScreen(endpoint, interval: 30)
            let service = screen.service
            await screen.startPlaying()
            @MainActor func stop() {
                let release = holdControl(screen)
                endpoint.use { $0.playing = false }
                service.notify(.interrupted)
                if moment == "together with the end" { service.notify(.resume) }
                release()
            }
            if moment == "during the start" {
                endpoint.use { [endpoint] script in
                    script.onStart = { endpoint.use { $0.playing = false }; service.notify(.interrupted) }
                }
                endpoint.use { $0.playing = false }
                service.notify(.interrupted)
                await until("STOP_NOT_RECOVERED_AT_ONCE") { endpoint.count("start") == 1 + burst }
            } else {
                for count in 1...burst {
                    stop()
                    await until("STOP_NOT_RECOVERED_AT_ONCE") { endpoint.count("start") == 1 + count && screen.diagnosticsNow().operation == nil }
                }
                let checks = endpoint.count("inspect")
                stop()
                await until("NEXT_STOP_NOT_CHECKED") { endpoint.count("inspect") > checks }
                check(endpoint.times("inspect")[checks] - endpoint.times("start").last! < 0.45, "NEXT_STOP_NOT_CHECKED")
            }
            await pause(0.7)
            check(endpoint.count("start") == 1 + burst, "RESTARTS_WITHOUT_PACING", "\(moment) \(endpoint.count("start"))")
            endpoint.use { $0.onStart = nil }
            await screen.close(endpoint)
        }
    },
    "burst-returns": {
        // After two quiet intervals a stop counts at once again.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        await screen.startPlaying()
        for row in 1...3 {
            for _ in 0..<LoopAudioService.Policy().burst {
                let starts = endpoint.count("start"), stopped = AudioSim.now
                endpoint.use { $0.playing = false }
                screen.service.notify(.interrupted)
                await until("STOP_NOT_RECOVERED") { endpoint.count("start") > starts && screen.diagnosticsNow().operation == nil }
                check(endpoint.times("start").last! - stopped < 0.45, "BURST_DID_NOT_RETURN", "row \(row)")
            }
            await pause(1.1)
        }
        await screen.close(endpoint)
    },
    "flood-during-slow-start": {
        // Starts take longer than the distance of the signals and still have to finish.
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.duration = 0.1 }
        let screen = makeScreen(endpoint)
        await screen.startPlaying()
        let shown = screen.shown.use { $0.count }
        let service = screen.service
        let flood = Flood(every: 0.05) { service.notify(.interrupted) }
        await pause(3)
        flood.end()
        let recovered = screen.shown.use { $0.dropFirst(shown).contains { $0.text.hasPrefix("Playing") } }
        check(recovered, "SIGNAL_FLOOD_STARVED_THE_RECOVERY")
        checkPacing(endpoint.times("start"), 0.5, "SIGNAL_FLOOD_MULTIPLIED_STARTS")
        await until("NOT_PLAYING_AFTER_FLOOD") { screen.playing }
        await screen.close(endpoint)
    },
    "failing-decoder": {
        // Every player soon fails to decode. None of them is used again, also when the next has to wait.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint, interval: 1)
        await screen.startPlaying()
        for count in 1...LoopAudioService.Policy().burst + 1 {
            screen.service.notify(.decoderFailed)
            await until("DECODER_ERROR_NOT_RECOVERED") { endpoint.count("start") == 1 + count && screen.diagnosticsNow().operation == nil }
        }
        checkPacing(endpoint.times("start"), 1, "RESTARTS_WITHOUT_PACING")
        check(endpoint.use { $0.log.filter { $0.name == "start" }.dropFirst().allSatisfy(\.rebuild) }, "WRONG_STAGE")
        await screen.close(endpoint)
    },
    "flapping-player": {
        // Each start works, but the player is soon stopped again and the system says so,
        // either while the start still runs or after its playback has been accepted.
        for delay in [0, 0.005] {
            let endpoint = ScriptedEndpoint()
            let screen = makeScreen(endpoint)
            let service = screen.service
            await screen.startPlaying()
            let stop: @Sendable () -> Void = { [endpoint] in
                endpoint.use { $0.playing = false }
                service.notify(.interrupted)
            }
            endpoint.use { script in
                script.onStart = { if delay == 0 { stop() } else { DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: stop) } }
            }
            stop()
            await pause(4)
            endpoint.use { $0.onStart = nil }
            let starts = endpoint.times("start")
            check(starts.count >= 7, "FLAPPING_PLAYER_NOT_RESTARTED", "\(starts.count)")
            checkPacing(starts, 0.5, "RESTARTS_WITHOUT_PACING")
            await until("NOT_PLAYING_AFTER_FLAPPING") { endpoint.use { $0.playing } && screen.playing }
            await screen.close(endpoint)
        }
    },
    "flapping-observed": {
        // The same without a stop signal: an early check finds each stop.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        let service = screen.service
        await screen.startPlaying()
        endpoint.use { [endpoint] script in
            script.onStart = { endpoint.use { $0.playing = false }; service.notify(.routeChanged) }
        }
        endpoint.use { $0.playing = false }
        await pause(4)
        endpoint.use { $0.onStart = nil }
        checkPacing(endpoint.times("start"), 0.5, "RESTARTS_WITHOUT_PACING")
        await until("NOT_PLAYING_AFTER_FLAPPING") { screen.playing }
        await screen.close(endpoint)
    },
    "repeated-failure-notice": {
        // While a retry waits, more notices of the same failure neither pull nor push it.
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint, interval: 2)
        screen.on()
        await until("NO_START") { endpoint.waiting == "start" }
        for _ in 0..<2 {
            let failed = AudioSim.now
            endpoint.reply(.failed)
            _ = await screen.diagnostics() // The failure has been taken in.
            while AudioSim.now - failed < 1 {
                screen.service.notify(.interrupted)
                screen.service.notify(.hint)
                await pause(0.01)
            }
            let last = AudioSim.now
            await until("RETRY_LOST") { endpoint.waiting == "start" }
            let retried = endpoint.times("start").last!
            check(retried - failed >= 2, "REPEATED_NOTICE_PULLED_THE_RETRY", "\(retried - failed)")
            check(retried - last < 2, "REPEATED_NOTICE_PUSHED_THE_RETRY", "\(retried - last)")
        }
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        await screen.close(endpoint)
    },
    "opportunities": {
        // A resumption is separate from an app activation, and On always counts.
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.failures = 1000 }
        let screen = makeScreen(endpoint, interval: 30)
        screen.on()
        await until("NO_START") { endpoint.count("start") == 1 }
        let burst = LoopAudioService.Policy().burst
        var expected = 1
        for _ in 0..<burst {
            screen.service.notify(.available)
            expected += 1
            await until("APP_ACTIVATION_NOT_USED_AT_ONCE") { endpoint.count("start") == expected }
        }
        screen.service.notify(.resume)
        expected += 1
        await until("RESUMPTION_NOT_USED_AT_ONCE") { endpoint.count("start") == expected }
        for _ in 0..<2 * burst {
            screen.on()
            expected += 1
            await until("EXPLICIT_ON_NOT_USED_AT_ONCE") { endpoint.count("start") == expected }
        }
        screen.service.notify(.mediaReset)
        expected += 1
        await until("MEDIA_RESET_NOT_USED_AT_ONCE") { endpoint.count("start") == expected }
        await screen.close(endpoint)
    },
    "opportunity-flood": {
        for event in [LoopAudioService.Event.resume, .available, .mediaReset] {
            let endpoint = ScriptedEndpoint()
            endpoint.use { $0.failures = 1000 }
            let screen = makeScreen(endpoint, interval: 0.3)
            screen.on()
            await until("NO_START") { endpoint.count("start") >= 1 }
            let service = screen.service
            let flood = Flood(every: 0.001) { service.notify(event) }
            await pause(2)
            flood.end()
            let starts = endpoint.times("start")
            check(starts.count > 1 + LoopAudioService.Policy().burst, "OPPORTUNITY_FLOOD_STOPPED_THE_RETRIES", "\(event) \(starts.count)")
            checkPacing(starts, 0.3, "OPPORTUNITY_FLOOD_MULTIPLIED_RETRIES")
            await screen.close(endpoint)
        }
    },
    "hint-flood": {
        // Spread over time, so that the signals do not merge before they are looked at.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        await screen.startPlaying()
        let service = screen.service
        let flood = Flood(every: 0.005) { service.notify(.hint) }
        await pause(2)
        flood.end()
        checkPacing(endpoint.times("inspect"), 0.5, "HINT_FLOOD_MULTIPLIED_CHECKS")
        await screen.close(endpoint)
    },
    "opportunity-during-failing-start": {
        for event in [LoopAudioService.Event.resume, .available, nil] {
            let endpoint = ScriptedEndpoint()
            endpoint.use { $0.hold = ["start"] }
            let screen = makeScreen(endpoint, interval: 5)
            screen.on()
            await until("NO_START") { endpoint.waiting == "start" }
            if let event { screen.service.notify(event) } else { screen.on() }
            _ = await screen.diagnostics()
            check(!endpoint.revoked, "OPPORTUNITY_REVOKED_A_RUNNING_RECOVERY")
            endpoint.use { $0.hold = [] }
            let returned = AudioSim.now
            endpoint.reply(.failed)
            await until("OPPORTUNITY_LOST") { screen.playing }
            check(endpoint.times("start").last! - returned < 2, "OPPORTUNITY_DURING_A_START_WAITED", "\(String(describing: event))")
            await screen.close(endpoint)
        }
    },
    "signal-used-once": {
        // The signal is taken with the failed result; its own later delivery repeats nothing.
        for explicit in [false, true] {
            let endpoint = ScriptedEndpoint()
            endpoint.use { $0.hold = ["start"] }
            let screen = makeScreen(endpoint, interval: 1)
            screen.on()
            await until("NO_START") { endpoint.waiting == "start" }
            let release = holdControl(screen)
            endpoint.reply(.failed)
            if explicit { screen.on() } else { screen.service.notify(.available) }
            release()
            await until("SIGNAL_LOST") { endpoint.waiting == "start" }
            let returned = AudioSim.now
            endpoint.reply(.failed)
            await until("REGULAR_RETRY_LOST") { endpoint.waiting == "start" }
            check(endpoint.times("start").last! - returned >= 1, "SIGNAL_ACTED_TWICE")
            endpoint.use { $0.hold = [] }
            endpoint.reply(.healthy)
            await screen.close(endpoint)
        }
    },
    "signal-before-choice": {
        // An older stop signal is settled by the Off and On that follow it.
        for renewed in [false, true] {
            let endpoint = ScriptedEndpoint()
            let screen = makeScreen(endpoint)
            await screen.startPlaying()
            let release = holdControl(screen)
            screen.service.notify(.interrupted)
            screen.off()
            if renewed { screen.on() }
            release()
            if renewed { await until("LATEST_ON_WAS_LOST") { screen.playing && endpoint.count("start") == 2 } } else { await screen.settle() }
            await pause(0.7)
            check(endpoint.names.filter { $0 != "inspect" } == (renewed ? ["start", "stop", "start"] : ["start", "stop"]),
                  "OLDER_SIGNAL_ACTED_AGAIN", "\(endpoint.names)")
            await screen.close(endpoint)
        }
    },
    "late-consumption": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint, interval: 2)
        screen.on()
        await until("NO_START") { endpoint.waiting == "start" }
        let release = holdControl(screen)
        endpoint.reply(.failed)
        await pause(2.05)
        endpoint.use { $0.hold = [] }
        let released = AudioSim.now
        release()
        await until("RETRY_LOST") { endpoint.count("start") == 2 }
        check(endpoint.times("start").last! - released < 1, "LATE_CONSUMPTION_ADDED_AN_INTERVAL")
        await screen.close(endpoint)
    },
    "check-at-once": {
        // Regular checks are never closer than 0.5 s, so a closer one came from the signal.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        await screen.startPlaying()
        for event in [LoopAudioService.Event.hint, .routeChanged, .available, .resume, nil] {
            await pause(1.1) // Two quiet intervals.
            let before = endpoint.count("inspect")
            await until("NO_REGULAR_CHECK") { endpoint.count("inspect") > before }
            let regular = endpoint.count("inspect")
            if let event { screen.service.notify(event) } else { screen.on() }
            await until("NO_CHECK") { endpoint.count("inspect") > regular }
            let times = endpoint.times("inspect")
            check(times[regular] - times[regular - 1] < 0.45, "SIGNAL_DID_NOT_ADVANCE_THE_CHECK", "\(String(describing: event))")
        }
        check(endpoint.count("start") == 1, "SIGNAL_RESTARTED_HEALTHY_PLAYBACK")
        await screen.close(endpoint)
    },
    "flood-keeps-the-warning": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint, interval: 0.05, warning: 0.2, stalled: 0.5)
        let service = screen.service
        screen.on()
        await until("NO_START") { endpoint.waiting == "start" }
        let flood = Flood(every: 0.002) { service.notify(.hint); service.notify(.available) }
        await until("SIGNAL_FLOOD_POSTPONED_THE_WARNING", timeout: 5) { screen.text == "Waiting for system audio completion" }
        flood.end()
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        await screen.close(endpoint)
    },
    "other-owner": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.failures = 2 }
        let screen = makeScreen(endpoint, interval: 0.8)
        screen.on()
        for count in 1...2 {
            await until("NO_START") { endpoint.count("start") >= count }
            let other = Screen(screen.service)
            if count == 1 {
                other.off()
                await until("OTHER_OWNER_NOT_TOLD") { other.text == "Off" && other.detail == "Shared playback is requested by another owner" }
            }
            screen.service.unregister(other.owner)
        }
        await until("RETRY_LOST") { screen.playing }
        checkSpacing(endpoint.times("start"), 0.8, "OTHER_OWNER_ERASED_THE_RETRY_TIME")
        await screen.close(endpoint)
    },

    // MARK: Missing or damaged file
    "asset": {
        let endpoint = ScriptedEndpoint(), claims = ClaimLog()
        endpoint.use { $0.invalidAsset = true }
        let screen = makeScreen(endpoint, claims, interval: 0.02)
        screen.on()
        @MainActor func blocked(_ starts: Int) async {
            await until("BAD_FILE_NOT_REPORTED") { endpoint.count("start") == starts && screen.text == "Waiting to resume: Silence.wav is missing" }
            await pause(0.1)
            let seen = await screen.diagnostics()
            check(endpoint.count("start") == starts && !seen.timerActive, "BAD_FILE_IS_READ_AGAIN_AND_AGAIN", "\(endpoint.count("start"))")
            check(screen.text == "Waiting to resume: Silence.wav is missing", "BAD_FILE_NO_LONGER_REPORTED", screen.text)
            claims.checkBalanced()
        }
        await blocked(1)
        screen.service.notify(.hint)
        screen.on(explicit: false)
        let others = [Screen(screen.service), Screen(screen.service)]
        others[0].off()
        screen.service.unregister(others[0].owner)
        await blocked(1)
        screen.service.notify(.available)
        await blocked(2)
        screen.service.notify(.resume)
        await blocked(3)
        check(endpoint.use { $0.log.last!.epoch == $0.log[0].epoch }, "BAD_FILE_SET_UP_THE_SESSION_AGAIN")
        screen.service.notify(.mediaLost)
        await blocked(3)
        screen.service.notify(.mediaReset)
        await blocked(4)
        let release = holdControl(screen)
        screen.on()
        screen.service.unregister(others[1].owner) // Must not take back the choice before it.
        release()
        await blocked(5)
        screen.off()
        await screen.settle()
        screen.on(explicit: false) // For example a loaded setting.
        await blocked(6)
        endpoint.use { $0.invalidAsset = false }
        screen.off()
        screen.on(explicit: false)
        await until("OFF_AND_ON_DID_NOT_RETRY_THE_FILE") { screen.playing }
        await screen.close(endpoint)
        claims.checkBalanced()
    },
    "asset-signal-during-read": {
        for (request, retries) in [("available", true), ("resume", true), ("on", true), ("off and on", true), ("hint", false), ("echo", false)] {
            let endpoint = ScriptedEndpoint()
            endpoint.use { $0.hold = ["start"] }
            let screen = makeScreen(endpoint)
            screen.on()
            await until("NO_START") { endpoint.waiting == "start" }
            switch request {
            case "available": screen.service.notify(.available)
            case "resume": screen.service.notify(.resume)
            case "on": screen.on()
            case "off and on": screen.off(); screen.on(explicit: false)
            case "hint": screen.service.notify(.hint)
            default: screen.on(explicit: false)
            }
            endpoint.use { $0.hold = [] }
            endpoint.reply(.invalidAsset)
            if retries {
                await until("RETRY_REQUEST_LOST_TO_AN_OLDER_READ") { screen.playing }
            } else {
                await pause(0.7)
                check(endpoint.count("start") == 1, "BAD_FILE_IS_READ_AGAIN", request)
            }
            await screen.close(endpoint)
        }
    },

    // MARK: Execution time
    "relapses": {
        // Every new failure episode gets its own execution time, also while main is busy.
        let sim = ExecutionTimeSim.shared
        let endpoint = ScriptedEndpoint()
        var policy = LoopAudioService.Policy()
        policy.interval = 0.01
        policy.burst = 1000
        let service = LoopAudioService(policy: policy, leaseProvider: RecoveryExecutionLease.platformProvider()) { _, _ in endpoint }
        let screen = Screen(service)
        await screen.startPlaying()
        for round in 2...61 {
            service.notify(.interrupted)
            let end = AudioSim.now + 10
            // The main thread stays occupied until the recovery has been accepted.
            while endpoint.count("start") < round || screen.diagnosticsNow().operation != nil {
                check(AudioSim.now < end, "RELAPSE_NOT_RECOVERED")
                block(0.0005)
            }
            check(sim.use { $0.begun.count } == round, "RELAPSE_WITHOUT_EXECUTION_TIME", "round \(round)")
        }
        await screen.close(endpoint)
        sim.use { world in
            check(world.tasks.isEmpty && world.wrongEnds == 0 && world.ended.count == 61, "CLAIM_NOT_ENDED_EXACTLY_ONCE")
            check(world.begun.allSatisfy { $0.name == "Loop sound recovery" }, "UNNAMED_BACKGROUND_TASK")
        }
    },
    "expired-claim": {
        let endpoint = ScriptedEndpoint(), claims = ClaimLog()
        endpoint.use { $0.failures = 1000 }
        let screen = makeScreen(endpoint, claims, interval: 0.01)
        screen.on()
        // The start comes after the answer to the request.
        await until("NO_CLAIM") { endpoint.count("start") > 0 && claims.log.use { $0.requested == 1 } }
        claims.log.use { $0.expire[0] }()
        check(claims.log.use { $0.ended == [1] }, "EXPIRED_CLAIM_KEPT")
        let starts = endpoint.count("start")
        await until("EXPIRATION_ENDED_THE_RECOVERY") { endpoint.count("start") > starts + 5 }
        let seen = await screen.diagnostics()
        check(seen.records.contains("Execution claim expired") || seen.records.count == 64, "EXPIRATION_NOT_RECORDED")
        check(claims.log.use { $0.requested } == 1, "RETRY_RENEWED_THE_CLAIM")
        endpoint.use { $0.failures = 0 }
        await until("RECOVERY_WITHOUT_A_CLAIM") { screen.playing }
        await screen.close(endpoint)
        claims.checkBalanced()
    },
    "off-ends-the-failure": {
        // A stored On after it starts at once and with a claim of its own, also if both arrive together.
        for together in [false, true] {
            let endpoint = ScriptedEndpoint(), claims = ClaimLog()
            endpoint.use { $0.failures = 1 }
            let screen = makeScreen(endpoint, claims, interval: 30)
            screen.on()
            await until("NO_START") { screen.text.hasPrefix("Waiting to resume:") }
            let release = together ? holdControl(screen) : {}
            screen.off()
            if !together { await screen.settle() }
            screen.on(explicit: false)
            release()
            await until("ON_WAITED_FOR_THE_OLD_FAILURE") { screen.playing }
            check(claims.log.use { $0.requested == 2 && $0.ended == [1, 2] }, "OLD_CLAIM_KEPT_AFTER_OFF")
            await screen.close(endpoint)
        }
    },
    "blocked-early-claim": {
        // A request made while a check runs may not return either. Nothing else waits for it.
        for off in [false, true] {
            let gate = DispatchSemaphore(value: 0), entered = Shared(0)
            let endpoint = ScriptedEndpoint(), claims = ClaimLog()
            let provider = claims.provider
            let screen = Screen(LoopAudioService(leaseProvider: { expired in
                if entered.use({ $0 += 1; return $0 == 2 }) { gate.wait() }
                return provider(expired)
            }) { _, _ in endpoint })
            await screen.startPlaying()
            endpoint.use { $0.hold = ["inspect"] }
            await until("NO_REGULAR_CHECK") { endpoint.waiting == "inspect" }
            screen.service.notify(.interrupted)
            await until("NO_CLAIM_WHILE_A_CALL_RUNS") { entered.use { $0 } == 2 }
            await until("CONTROL_WAITS_FOR_THE_CLAIM") { screen.text == "Waiting to resume audio" }
            if off { screen.off() }
            await until("CONTROL_WAITS_FOR_THE_CLAIM") { screen.text.hasPrefix(off ? "Off \u{2014} waiting" : "Audio transition delayed") }
            endpoint.use { $0.hold = [] }
            endpoint.reply(.healthy)
            if !off { await until("RECOVERY_WAITS_FOR_THE_CLAIM") { endpoint.count("start") == 2 && screen.playing } }
            await screen.close(endpoint)
            gate.signal()
            await until("LATE_GRANT_KEPT") { claims.log.use { $0.ended == [1, 2] } }
            check(entered.use { $0 } == 2, "ONE_EPISODE_TWO_CLAIMS")
        }
    },
    "blocked-claim": {
        let gate = DispatchSemaphore(value: 0)
        let endpoint = ScriptedEndpoint(), claims = ClaimLog()
        let provider = claims.provider
        let service = LoopAudioService(leaseProvider: { expired in gate.wait(); return provider(expired) }) { _, _ in endpoint }
        let screen = Screen(service)
        screen.on()
        await until("CLAIM_REQUEST_NOT_MARKED") { screen.text == "Activating audio session" }
        var seen = await screen.diagnostics()
        while seen.step != .executionClaim { await pause(0.001); seen = await screen.diagnostics() }
        check(seen.phase == .protecting && seen.stepReturnedAt == nil && endpoint.names.isEmpty, "AUDIO_STARTED_BEFORE_THE_CLAIM")
        screen.off()
        seen = await screen.diagnostics()
        check(seen.operation != nil && !seen.timerActive, "BLOCKED_CLAIM_WAS_FAKE_COMPLETED")
        gate.signal()
        await screen.close(endpoint)
        check(claims.log.use { $0.ended == [1] }, "LATE_GRANT_KEPT_AFTER_OFF")
    },

    // MARK: A player that stands still
    "still-player": {
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint)
        await screen.startPlaying()
        await until("ADVANCING_POSITION_NOT_SHOWN") { screen.detail == "Playback position advancing" }
        endpoint.use { $0.still = true }
        await until("STILL_PLAYER_NOT_REPORTED", timeout: 15) { screen.detail == "Playback progress is suspect" }
        await pause(4)
        check(screen.playing && screen.detail == "Playback progress is suspect", "REPORT_WITHDRAWN", screen.detail)
        check(endpoint.count("start") == 1, "SUSPICION_ALONE_RESTARTED_PLAYBACK")
        let checks = endpoint.times("inspect")
        check(zip(checks, checks.dropFirst(3)).contains { $1 - $0 < 0.4 }, "POSITION_NOT_PROBED_IN_A_GROUP")
        endpoint.use { $0.still = false }
        await until("RESUMED_PROGRESS_NOT_SHOWN") { screen.detail == "Playback position advancing" }
        screen.service.notify(.routeChanged)
        await until("ROUTE_CHANGE_KEPT_OLD_SAMPLES") { screen.detail == "Playback reported by the system" }
        await screen.close(endpoint)
    },
    "still-player-rebuilt": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.still = true }
        let screen = makeScreen(endpoint, rebuilds: true)
        await screen.startPlaying()
        await until("PERMITTED_REBUILD_MISSING", timeout: 15) { endpoint.count("start") == 2 }
        checkSpacing(endpoint.times("start"), 6, "REBUILD_BEFORE_TWO_WINDOWS")
        check(endpoint.use { $0.log.last { $0.name == "start" }!.rebuild }, "REBUILD_REUSED_THE_PLAYER")
        await pause(8)
        check(endpoint.count("start") == 2, "MORE_THAN_ONE_REBUILD_PER_EPISODE")
        await screen.close(endpoint)
    }
]
