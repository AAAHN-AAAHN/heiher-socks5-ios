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
        let began = AudioSim.now
        for event in [LoopAudioService.Event.hint, .routeChanged, .available, .resume] {
            for _ in 0..<1000 { screen.service.notify(event) }
        }
        await pause(0.3)
        check(endpoint.count("start") == 1, "HEALTHY_PLAYBACK_WAS_RESTARTED")
        // Three kinds of signals beside the regular checks.
        let checks = endpoint.count("inspect"), allowed = 3 * LoopAudioService.Policy().burst + 1 + Int((AudioSim.now - began) / 0.5)
        check(checks <= allowed, "HINT_FLOOD_MULTIPLIED_CHECKS", "\(checks)")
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
        await screen.close(endpoint)
    },
    "main-thread-busy": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.failures = 100 }
        let screen = makeScreen(endpoint)
        screen.on()
        await until("NO_START") { endpoint.count("start") >= 1 }
        block(1.8)
        let starts = endpoint.times("start")
        check(starts.count >= 3, "TIMER_DEPENDS_ON_THE_MAIN_THREAD", "\(starts.count)")
        checkSpacing(starts, 0.5, "RETRY_CAME_EARLY")
        await screen.close(endpoint)
    },
    "diagnostics": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.failures = 60 }
        let screen = makeScreen(endpoint, interval: 0.002)
        await screen.startPlaying()
        let seen = await screen.diagnostics()
        check(seen.records.count == 64, "EVENT_RING_SIZE", "\(seen.records.count)")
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
        for index in 0..<100_000 { screen.service.notify(index % 17 == 0 ? .interrupted : .available) }
        let seen = await screen.diagnostics()
        check(seen.scheduledIngress <= 1, "SIGNALS_QUEUED_UP")
        check(endpoint.names == ["start"], "STORM_STARTED_MORE_WORK")
        endpoint.use { $0.hold = [] }
        screen.off()
        endpoint.reply(.healthy)
        await screen.close(endpoint)
        check(endpoint.names == ["start", "stop"], "OFF_AFTER_STORM", "\(endpoint.names)")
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
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.hold = ["start"] }
        let screen = makeScreen(endpoint)
        screen.on()
        await until("NO_START") { endpoint.waiting == "start" }
        screen.off()
        check(endpoint.revoked, "OFF_DID_NOT_REVOKE_THE_START")
        screen.on()
        check(endpoint.revoked, "NEWER_ON_REVIVED_THE_OLD_START")
        await until("ON_DOES_NOT_SHOW_THAT_IT_WAITS") { screen.text == waiting }
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        await until("LATEST_ON_WAS_LOST") { screen.playing }
        check(endpoint.names.filter { $0 != "inspect" } == ["start", "stop", "start"], "RELEASE_BARRIER_LOST", "\(endpoint.names)")
        await screen.close(endpoint)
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
        for event in [LoopAudioService.Event.hint, .available, .resume, .interrupted, .mediaLost, .mediaReset, .routeChanged, .decoderFailed] {
            screen.service.notify(event)
        }
        let seen = await screen.diagnostics()
        check(seen.scheduledIngress == 0 && !seen.timerActive && endpoint.names.count == before, "SIGNAL_WORKED_WHILE_OFF")
        let epoch = endpoint.use { $0.log.last { $0.name == "start" }!.epoch }
        await screen.startPlaying()
        check(endpoint.use { $0.log.last { $0.name == "start" }!.epoch } > epoch, "RESET_WHILE_OFF_WAS_FORGOTTEN")
        await screen.close(endpoint)
    },

    // MARK: Signals and pacing
    "second-stop": {
        // Another stop during the recovery revokes it and restarts at once.
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint, interval: 5)
        await screen.startPlaying()
        endpoint.use { $0.hold = ["start"] }
        screen.service.notify(.interrupted)
        await until("STOP_NOT_RECOVERED") { endpoint.waiting == "start" }
        screen.service.notify(.interrupted)
        await until("SECOND_STOP_DID_NOT_REVOKE_THE_RECOVERY") { endpoint.revoked }
        let returned = AudioSim.now
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        await until("SECOND_STOP_NOT_RECOVERED") { endpoint.count("start") == 3 }
        check(endpoint.times("start").last! - returned < 2, "SECOND_STOP_WAITED_FOR_THE_INTERVAL")
        await until("NOT_PLAYING_AFTER_SECOND_STOP") { screen.playing }
        await screen.close(endpoint)
    },
    "stop-during-check": {
        let endpoint = ScriptedEndpoint()
        let screen = makeScreen(endpoint, interval: 5)
        await screen.startPlaying()
        endpoint.use { $0.hold = ["inspect"] }
        await until("NO_REGULAR_CHECK") { endpoint.waiting == "inspect" }
        screen.service.notify(.decoderFailed)
        await until("STOP_DID_NOT_REVOKE_THE_CHECK") { endpoint.revoked }
        let returned = AudioSim.now
        endpoint.use { $0.hold = [] }
        endpoint.reply(.healthy)
        await until("STOP_DURING_CHECK_NOT_RECOVERED") { endpoint.count("start") == 2 }
        check(endpoint.times("start").last! - returned < 2, "STOP_DURING_CHECK_WAITED_FOR_THE_INTERVAL")
        check(endpoint.use { $0.log.last { $0.name == "start" }!.rebuild }, "FAILED_PLAYER_WAS_REUSED")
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
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.failures = 1000 }
        let screen = makeScreen(endpoint, interval: 0.3)
        screen.on()
        await until("NO_START") { endpoint.count("start") >= 1 }
        let service = screen.service
        let flood = Flood(every: 0.001) { service.notify(.resume) }
        await pause(2)
        flood.end()
        let starts = endpoint.times("start")
        check(starts.count > 1 + LoopAudioService.Policy().burst, "OPPORTUNITY_FLOOD_STOPPED_THE_RETRIES", "\(starts.count)")
        checkPacing(starts, 0.3, "OPPORTUNITY_FLOOD_MULTIPLIED_RETRIES")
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
            var advanced = false
            for _ in 0..<5 where !advanced {
                await pause(1.1) // Two quiet intervals.
                let before = endpoint.count("inspect")
                await until("NO_REGULAR_CHECK") { endpoint.count("inspect") > before }
                if let event { screen.service.notify(event) } else { screen.on() }
                let regular = endpoint.count("inspect")
                await until("NO_CHECK") { endpoint.count("inspect") > regular }
                let times = endpoint.times("inspect")
                advanced = times[regular] - times[regular - 1] < 0.45
            }
            check(advanced, "SIGNAL_DID_NOT_ADVANCE_THE_CHECK", "\(String(describing: event))")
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
        await until("NO_CLAIM") { claims.log.use { $0.requested == 1 } }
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
        endpoint.use { $0.still = false }
        await until("RESUMED_PROGRESS_NOT_SHOWN") { screen.detail == "Playback position advancing" }
        await screen.close(endpoint)
    },
    "still-player-rebuilt": {
        let endpoint = ScriptedEndpoint()
        endpoint.use { $0.still = true }
        let screen = makeScreen(endpoint, rebuilds: true)
        await screen.startPlaying()
        let began = AudioSim.now
        await until("PERMITTED_REBUILD_MISSING", timeout: 15) { endpoint.count("start") == 2 }
        check(AudioSim.now - began >= 6, "REBUILD_BEFORE_TWO_WINDOWS")
        check(endpoint.use { $0.log.last { $0.name == "start" }!.rebuild }, "REBUILD_REUSED_THE_PLAYER")
        await pause(8)
        check(endpoint.count("start") == 2, "MORE_THAN_ONE_REBUILD_PER_EPISODE")
        await screen.close(endpoint)
    }
]
