import Dispatch
import Foundation
#if canImport(Combine)
import Combine
#endif

// What the screens use: accepted intent, publication order, notifications and location.
// Audio runs through the actual service and adapter on the simulated platform.

private let sim = AudioSim.shared

@MainActor private final class Fixture {
    let service: LoopAudioService
    var app: BackgroundKeepAlive!
    init() {
        service = LoopAudioService.tested()
        service.observeAudioNotifications(BackgroundKeepAlive.audioNotifications,
                                          normalize: { BackgroundKeepAlive.audioEventValue($0) })
        app = BackgroundKeepAlive(audioService: service)
    }
    var playing: Bool { app.audioState == "Playing silent WAV continuously" }
    func startPlaying() async {
        app.setAudio(true)
        await until("START_DID_NOT_PLAY") { playing }
    }
    /// Checks Off through an owner of its own, which also waits for the release.
    func close() async {
        app.setAudio(false)
        app.setLocation(false)
        let screen = Screen(service)
        await screen.close()
        await until("OFF_NOT_SHOWN") { app.audioState == "Off" && app.audioDetail == "" }
    }
}

/// The audio switch of AppRoot. A plain value stands for its stored setting.
@MainActor private final class Root {
    let keepAlive: BackgroundKeepAlive
    var audioEnabled = false
    init(_ app: BackgroundKeepAlive) { keepAlive = app }
    func set(_ value: Bool) {
        // check_audio.py puts the setter from AppRoot.swift here.
    }
    /// A changed setting comes back through onChange.
    func echo() { keepAlive.syncAudio(audioEnabled) }
}

private let guestBundle = "/var/mobile/Containers/Data/Application/C/Documents/Applications/hev.Socks5.app"

/// The service that the app really uses, in a process that looks like this from inside.
@MainActor private func production(_ images: [LoadedImage], bundle: String = installedApp,
                                   inExtension: Bool = false, inOtherApp: Bool = false) async {
    loadedImages = images
    mainBundlePath = bundle
    let app = BackgroundKeepAlive(), time = ExecutionTimeSim.shared
    app.setAudio(true)
    await until("START_DID_NOT_PLAY") { app.audioState.hasPrefix("Playing") }
    // Every claim so far, if all of them are given back and of the right kind.
    let claims = {
        time.use { world in
            inExtension ? (world.begun.isEmpty && world.activities.isEmpty ? world.activitiesReturned : 0)
                : (world.activitiesBegun == 0 && world.tasks.isEmpty ? world.ended.count : 0)
        }
    }
    await until("WRONG_PROTECTION_FOR_THE_PROCESS") { claims() == 1 }
    sim.interrupt()
    await until("RECOVERY_WITHOUT_EXECUTION_TIME") { claims() >= 2 && sim.use { $0.playing } && app.audioState.hasPrefix("Playing") }
    // Both apply to the whole session, so they are only for one of our own.
    let set = ["alerts", "disconnect"].filter { sim.count($0) > 0 }
    check(set.count == (inOtherApp ? 0 : 2), inOtherApp ? "PREFERENCES_OF_ANOTHER_APP_CHANGED" : "PREFERENCES_NOT_SET", "\(set)")
    check(app.audioIsBestEffort == inOtherApp, "WRONG_PROMISE_ON_THE_SCREEN")
    app.setAudio(false)
    await until("OFF_LEFT_PLAYBACK") { app.audioState == "Off" && sim.use { !$0.active && $0.players == 0 } }
}

private func notification(_ name: Notification.Name, _ info: [String: Any]? = nil) -> Notification {
    Notification(name: name, userInfo: info)
}

let facadeCases: [String: AudioCase] = [
    // MARK: Audio
    "process-app": { await production([LoadedImage(path: installedApp + "/Socks5")]) },
    "process-app-with-inserted-library": {
        await production([LoadedImage(path: "/usr/lib/libMainThreadChecker.dylib", type: MH_DYLIB), LoadedImage(path: installedApp + "/Socks5")])
    },
    "process-app-with-similar-name": {
        let bundle = "/private/var/containers/Bundle/Application/A/My.appex.tools/Socks5.app"
        await production([LoadedImage(path: bundle + "/Socks5")], bundle: bundle)
    },
    "process-app-through-link": {
        // As on a device, /var is a link to /private/var, and the two sides may differ in it.
        let root = FileManager.default.temporaryDirectory.path + "/process-\(UUID())", app = "/containers/Bundle/Application/A/Socks5.app"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try! FileManager.default.createDirectory(atPath: root + "/private/var" + app, withIntermediateDirectories: true)
        try! Data().write(to: URL(fileURLWithPath: root + "/private/var" + app + "/Socks5"))
        try! FileManager.default.createSymbolicLink(atPath: root + "/var", withDestinationPath: "private/var")
        await production([LoadedImage(path: root + "/private/var" + app + "/Socks5")], bundle: root + "/var" + app)
    },
    "process-extension": {
        await production([LoadedImage(path: liveContainer + "/PlugIns/LiveProcess.appex/LiveProcess")], bundle: guestBundle, inExtension: true)
    },
    "process-guest": {
        await production([LoadedImage(path: liveContainer + "/LiveContainer")], bundle: guestBundle, inOtherApp: true)
    },
    "process-guest-in-app-group": {
        let bundle = "/private/var/mobile/Containers/Shared/AppGroup/D/LiveContainer/Applications/hev.Socks5.app"
        await production([LoadedImage(path: liveContainer + "/LiveContainer")], bundle: bundle, inOtherApp: true)
    },
    "process-guest-of-hidden-host": {
        // LiveContainer can show the guest's own executable instead of itself.
        setenv("LC_HOME_PATH", "/var/mobile/Containers/Data/Application/C", 1)
        await production([LoadedImage(path: guestBundle + "/Socks5")], bundle: guestBundle, inOtherApp: true)
    },
    "process-extension-of-hidden-host": {
        setenv("LC_HOME_PATH", "/var/mobile/Containers/Data/Application/C", 1)
        setenv("LP_HOME_PATH", "/var/mobile/Containers/Data/PluginKitPlugin/E", 1)
        await production([LoadedImage(path: guestBundle + "/Socks5")], bundle: guestBundle, inExtension: true)
    },
    "process-guest-with-similar-name": {
        await production([LoadedImage(path: installedApp + ".host/LiveContainer")], inOtherApp: true)
    },
    "process-unknown": { await production([], inOtherApp: true) },
    "nested-off": {
        // An observer that turns audio off while On is still being published wins.
        let test = Fixture(), app = test.app!
        var nested = 0
        let subscription = app.objectWillChange.sink { _ in
            if app.audioEnabled { nested += 1; app.setAudio(false) }
        }
        app.setAudio(true)
        check(nested == 1 && !app.audioEnabled, "OLDER_ON_OVERWROTE_NESTED_OFF")
        await test.close()
        check(sim.use { !$0.playing }, "NESTED_OFF_LEFT_PLAYBACK")
        subscription.cancel()
    },
    "off-while-playing-is-shown": {
        let test = Fixture(), app = test.app!
        var nested = 0
        let subscription = app.objectWillChange.sink { _ in
            guard nested == 0 && test.playing else { return }
            check(app.audioDetail.hasPrefix("Playback"), "HALF_A_STATE_PUBLISHED", app.audioDetail)
            nested += 1
            app.setAudio(false)
        }
        app.setAudio(true)
        await until("OFF_LOST_DURING_PUBLICATION") { nested == 1 && app.audioState == "Off" }
        check(!app.audioEnabled && app.audioDetail == "", "PUBLICATION_OVERWROTE_OFF")
        subscription.cancel()
        await test.close()
    },
    "echo": {
        let test = Fixture(), app = test.app!
        await test.startPlaying()
        var publications = 0
        let subscription = app.objectWillChange.sink { _ in publications += 1 }
        for _ in 0..<10_000 { app.syncAudio(true) }
        check(publications == 0, "UNCHANGED_SETTING_PUBLISHED")
        for _ in 0..<100 { app.restore() }
        await pause(0.7)
        check(sim.count("play") == 1 && test.playing, "RESTORED_VIEW_RESTARTED_PLAYBACK")
        subscription.cancel()
        await test.close()
    },
    "opened-app": {
        // The view restores the facade whenever the app becomes active, which tries at once.
        var policy = LoopAudioService.Policy()
        policy.interval = 30
        let app = BackgroundKeepAlive(audioService: LoopAudioService.tested(policy: policy))
        sim.use { $0.reject["activate"] = 1 }
        app.setAudio(true)
        await until("FAILURE_NOT_SHOWN") { app.audioState.hasPrefix("Waiting to resume:") }
        app.restore()
        await until("OPENED_APP_DID_NOT_TRY") { app.audioState.hasPrefix("Playing") }
        app.setAudio(false)
        await until("OFF_NOT_SHOWN") { app.audioState == "Off" }
    },
    "owner": {
        let test = Fixture(), idle = BackgroundKeepAlive(audioService: test.service)
        var publications = 0
        let subscription = idle.objectWillChange.sink { _ in publications += 1 }
        await test.startPlaying()
        await until("ADVANCING_POSITION_NOT_SHOWN") { test.app.audioDetail == "Playback position advancing" }
        check(publications == 1 && idle.audioState == "Off" && idle.audioDetail != "", "UNCHANGED_STATE_PUBLISHED", "\(publications)")
        subscription.cancel()
        var second: BackgroundKeepAlive? = BackgroundKeepAlive(audioService: test.service)
        second!.setAudio(true)
        let released = { [weak app = test.app] in app == nil }
        test.app = nil
        check(released(), "SERVICE_RETAINS_ITS_OWNER")
        await pause(0.1)
        check(sim.use { $0.playing } && sim.count("deactivate") == 0, "OLD_OWNER_STOPPED_THE_NEW_ONE")
        second = nil
        await until("LAST_OWNER_LEFT_PLAYBACK") { sim.use { !$0.playing && !$0.active && $0.players == 0 } }
        check(sim.count("deactivate") == 1, "RELEASED_MORE_THAN_ONCE")
    },
    "notifications": {
        let test = Fixture(), names = BackgroundKeepAlive.audioNotifications
        check(names.count == (AudioSim.modern ? 17 : 14) && Set(names).count == names.count, "NOTIFICATION_LIST", "\(names.count)")
        let service = LoopAudioService { _, _ in ScriptedEndpoint() }
        let delivered = Shared([(name: Notification.Name, main: Bool)]())
        service.observeAudioNotifications(names) { note in
            delivered.use { $0.append((note.name, Thread.isMainThread)) }
            return .hint
        }
        service.observeAudioNotifications(names) { _ in check(false, "SUBSCRIBED_TWICE"); return .hint }
        for name in names { AudioSim.post(name) }
        check(delivered.use { $0.map(\.name) } == names, "NOTIFICATION_NOT_OBSERVED")
        DispatchQueue.global().async { for name in names { AudioSim.post(name) } }
        await until("NOTIFICATION_NOT_OBSERVED") { delivered.use { $0.count } == 2 * names.count }
        check(delivered.use { $0.suffix(names.count).allSatisfy { !$0.main } }, "SIGNAL_WAITED_FOR_THE_MAIN_THREAD")
        // Off stays Off whatever the system reports.
        await test.startPlaying()
        test.app.setAudio(false)
        check(test.app.audioState == "Off \u{2014} stopping" && test.app.audioDetail == "", "OFF_NOT_SHOWN_AT_ONCE", test.app.audioState)
        await until("OFF_NOT_SHOWN") { test.app.audioState == "Off" }
        let calls = sim.use { $0.calls.count }
        for name in names { AudioSim.post(name) }
        await pause(0.7)
        check(sim.use { $0.calls.count } == calls && test.app.audioState == "Off", "NOTIFICATION_WORKED_WHILE_OFF")
        await test.close()
    },
    "notification-meaning": {
        typealias Session = AVAudioSession
        let type = AVAudioSessionInterruptionTypeKey, option = AVAudioSessionInterruptionOptionKey
        let began = Session.InterruptionType.began.rawValue, ended = Session.InterruptionType.ended.rawValue
        var expected: [(Notification, LoopAudioService.Event)] = [
            (notification(Session.interruptionNotification, [type: began]), .interrupted),
            (notification(Session.interruptionNotification, [type: ended, option: Session.InterruptionOptions.shouldResume.rawValue]), .resume),
            (notification(Session.interruptionNotification, [type: ended]), .resume),
            (notification(Session.interruptionNotification, [type: UInt(99)]), .hint),
            (notification(Session.interruptionNotification), .hint),
            (notification(Session.mediaServicesWereLostNotification), .mediaLost),
            (notification(Session.mediaServicesWereResetNotification), .mediaReset),
            (notification(Session.routeChangeNotification), .routeChanged),
            (notification(Session.silenceSecondaryAudioHintNotification), .hint),
            (notification(Session.outputMuteStateChangeNotification), .hint),
            (notification(UIApplication.willResignActiveNotification), .hint),
            (notification(UIApplication.didEnterBackgroundNotification), .hint),
            (notification(UIApplication.willEnterForegroundNotification), .available),
            (notification(UIApplication.protectedDataDidBecomeAvailableNotification), .available)
        ]
        if AudioSim.modern {
            let context = Session.deactivationContextKey, advice = Session.resumptionContextKey
            expected += [
                (notification(Session.didBecomeInactiveNotification, [context: Session.DeactivationContext(.app)]), .hint),
                (notification(Session.didBecomeInactiveNotification, [context: Session.DeactivationContext(.system)]), .interrupted),
                (notification(Session.didBecomeInactiveNotification, [context: "unknown"]), .interrupted),
                (notification(Session.didBecomeInactiveNotification), .interrupted),
                (notification(Session.didBecomeActiveNotification), .hint),
                (notification(Session.resumptionRecommendationNotification, [advice: Session.ResumptionContext(.shouldResume)]), .resume),
                (notification(Session.resumptionRecommendationNotification, [advice: Session.ResumptionContext(.shouldNotResume)]), .hint),
                (notification(Session.resumptionRecommendationNotification), .resume)
            ]
        }
        for (note, event) in expected {
            let found = BackgroundKeepAlive.audioEventValue(note)
            check(found == event, "NOTIFICATION_MEANING", "\(note.name.rawValue) \(String(describing: note.userInfo)): \(found)")
        }
    },
    "own-release-reported-late": {
        // The release of an earlier Off may be reported after a newer On.
        let test = Fixture()
        await test.startPlaying()
        test.app.setAudio(false)
        await test.startPlaying()
        let key = AVAudioSession.deactivationContextKey
        for _ in 0..<100 {
            AudioSim.post(AVAudioSession.didBecomeInactiveNotification, [key: AVAudioSession.DeactivationContext(.app)])
        }
        await pause(0.7)
        check(sim.count("play") == 2 && test.playing, "OWN_RELEASE_STOPPED_NEWER_PLAYBACK")
        // Host code in the same process may deactivate the session too. The player tells.
        sim.interrupt(posts: false)
        AudioSim.post(AVAudioSession.didBecomeInactiveNotification, [key: AVAudioSession.DeactivationContext(.app)])
        await until("DEACTIVATION_BY_THE_HOST_NOT_RECOVERED") { sim.use { $0.playing } && test.playing }
        await test.close()
    },

    // MARK: Location
    "location": {
        let test = Fixture(), app = test.app!
        app.restore()
        check(CLLocationManager.instances.isEmpty, "LOCATION_STARTED_WHILE_OFF")
        CLLocationManager.notifiesNewDelegate = true
        app.setLocation(true)
        let manager = CLLocationManager.instances[0]
        check(manager.starts == 1 && manager.startedConfigured, "LOCATION_SETUP")
        var publications = 0
        let subscription = app.objectWillChange.sink { _ in publications += 1 }
        for _ in 0..<50 { app.restore(); app.locationManagerDidChangeAuthorization(manager) }
        check(CLLocationManager.instances.count == 1 && manager.starts == 1, "RESTORED_VIEW_RESTARTED_LOCATION")
        check(publications == 0, "UNCHANGED_LOCATION_PUBLISHED")
        subscription.cancel()
        app.locationManager(manager, didUpdateLocations: [])
        check(app.readCount == 0, "EMPTY_UPDATE_COUNTED")
        app.locationManager(manager, didUpdateLocations: [CLLocation(), CLLocation()])
        check(app.readCount == 1 && app.lastRead != nil && app.locationState == "Continuous location active", "UPDATE_NOT_SHOWN")
        app.locationManager(manager, didFailWithError: CLError(code: .locationUnknown))
        app.restore()
        check(app.locationEnabled && manager.stops == 0 && manager.starts == 1 && app.locationState.hasPrefix("Location error:"), "TEMPORARY_ERROR_ENDED_LOCATION")
        app.locationManager(manager, didFailWithError: CLError(code: .denied))
        app.locationManager(manager, didUpdateLocations: [CLLocation()])
        check(app.locationEnabled && manager.stops == 1 && app.readCount == 1, "DENIAL_CHANGED_THE_CHOICE")
        app.locationManagerDidChangeAuthorization(manager)
        check(CLLocationManager.instances.count == 1 && manager.starts == 2, "NEW_PERMISSION_DID_NOT_RESTART_LOCATION")
        // Neither switch touches the other.
        await test.startPlaying()
        app.setLocation(false)
        check(app.audioEnabled && sim.use { $0.playing } && manager.delegate == nil && manager.stops == 2, "LOCATION_OFF_CHANGED_AUDIO")
        @MainActor func oldCallbacks(_ expected: String) {
            app.locationManager(manager, didUpdateLocations: [CLLocation()])
            app.locationManager(manager, didFailWithError: CLError(code: .denied))
            app.locationManagerDidChangeAuthorization(manager)
            check(app.readCount == 1 && manager.starts == 2 && app.locationState == expected, "OLD_LOCATION_CALLBACK_WAS_USED", app.locationState)
        }
        oldCallbacks("Off")
        app.setLocation(true)
        oldCallbacks("Waiting for a location update")
        app.setAudio(false)
        check(app.locationEnabled && CLLocationManager.instances[1].starts == 1 && CLLocationManager.instances[1].stops == 0, "AUDIO_OFF_CHANGED_LOCATION")
        await test.close()
    },
    "location-permission": {
        let application = UIApplication.shared
        for granted in [CLAuthorizationStatus.authorizedWhenInUse, .authorizedAlways] {
            for state in [UIApplication.State.active, .inactive, .background] {
                CLLocationManager.authorization = granted
                application.applicationState = .active
                let app = BackgroundKeepAlive()
                app.setLocation(true)
                let manager = CLLocationManager.instances.last!
                check(manager.starts == 1 && manager.requests == 0, "GRANTED_LOCATION_NOT_STARTED")
                // The user resets the permission while location runs.
                application.applicationState = state
                CLLocationManager.authorization = .notDetermined
                for _ in 0..<50 { app.restore(); app.locationManagerDidChangeAuthorization(manager) }
                app.locationManager(manager, didUpdateLocations: [CLLocation()])
                check(manager.stops == 1 && manager.starts == 1 && app.locationEnabled && app.readCount == 0, "PERMISSION_RESET")
                check(manager.requests == (state == .active ? 1 : 0), "PERMISSION_REQUESTED_IN_THE_BACKGROUND")
                CLLocationManager.authorization = granted
                app.locationManagerDidChangeAuthorization(manager)
                // Whatever the permission, a session starts only in the foreground.
                let deferred = state != .active
                check(manager.starts == (deferred ? 1 : 2), "LOCATION_START_AFTER_NEW_PERMISSION")
                check(!deferred || app.locationState == "Return to the app to start the location session", "DEFERRED_START_NOT_SHOWN")
                application.applicationState = .active
                for _ in 0..<50 { app.restore() }
                check(manager.starts == 2, "DEFERRED_LOCATION_NOT_STARTED")
                application.applicationState = .background
                app.restore()
                check(manager.starts == 2 && manager.stops == 1, "RUNNING_LOCATION_TOUCHED_IN_THE_BACKGROUND")
                CLLocationManager.authorization = .denied
                app.locationManagerDidChangeAuthorization(manager)
                check(manager.stops == 2, "REFUSED_LOCATION_NOT_STOPPED")
                app.setLocation(false)
            }
        }
        // The first question is asked once and only on screen.
        CLLocationManager.authorization = .notDetermined
        application.applicationState = .inactive
        let app = BackgroundKeepAlive()
        app.setLocation(true)
        var manager = CLLocationManager.instances.last!
        check(manager.requests == 0, "PERMISSION_REQUESTED_IN_THE_BACKGROUND")
        application.applicationState = .active
        for _ in 0..<50 { app.restore(); app.locationManagerDidChangeAuthorization(manager) }
        check(manager.requests == 1 && manager.starts == 0 && manager.stops == 0, "PERMISSION_REQUESTED_TWICE")
        app.setLocation(false)
        app.setLocation(true)
        manager = CLLocationManager.instances.last!
        check(manager.requests == 1, "NEW_CHOICE_DID_NOT_ASK")
        for refused in [CLAuthorizationStatus.denied, .restricted] {
            CLLocationManager.authorization = refused
            app.locationManagerDidChangeAuthorization(manager)
            app.restore()
            check(app.locationEnabled && manager.starts == 0, "LOCATION_STARTED_WITHOUT_PERMISSION")
            check(app.locationState == "Location access unavailable; enable it in iOS Settings", "REFUSED_PERMISSION_NOT_EXPLAINED", app.locationState)
        }
        // The user lets the app ask again.
        CLLocationManager.authorization = .notDetermined
        app.locationManagerDidChangeAuthorization(manager)
        check(manager.requests == 2, "WITHDRAWN_REFUSAL_DID_NOT_ASK")
        app.setLocation(false)
    },
    "location-callback-in-stop": {
        // A newer permission or an Off that arrives inside a stop is not undone by its caller.
        for reason in ["reset", "refused", "error"] {
            for off in [false, true] {
                CLLocationManager.authorization = .authorizedAlways
                let app = BackgroundKeepAlive()
                app.setLocation(true)
                let manager = CLLocationManager.instances.last!
                CLLocationManager.duringStop = { manager in
                    CLLocationManager.authorization = .authorizedAlways
                    if off { app.setLocation(false) } else { app.locationManagerDidChangeAuthorization(manager) }
                }
                switch reason {
                case "error": app.locationManager(manager, didFailWithError: CLError(code: .denied))
                default:
                    CLLocationManager.authorization = reason == "reset" ? .notDetermined : .denied
                    app.locationManagerDidChangeAuthorization(manager)
                }
                check(manager.starts == (off ? 1 : 2) && manager.requests == 0 && app.locationEnabled != off
                    && app.locationState == (off ? "Off" : "Waiting for a location update"), "OLDER_STOP_UNDID_A_NEWER_CALLBACK", "\(reason) \(app.locationState)")
                app.locationManager(manager, didUpdateLocations: [CLLocation()])
                check(app.readCount == (off ? 0 : 1), "OLDER_STOP_UNDID_A_NEWER_CALLBACK", reason)
                app.setLocation(false)
            }
        }
    },
    "location-nested": {
        // A choice made while an older one is being published wins, including its effects.
        for scenario in ["off-in-on", "on-in-off", "off-in-start", "off-in-request", "off-in-update", "on-after-off-state"] {
            CLLocationManager.authorization = scenario == "off-in-request" ? .notDetermined : .authorizedAlways
            let app = BackgroundKeepAlive()
            let nestedOn = ["on-in-off", "on-after-off-state"].contains(scenario)
            if nestedOn || scenario == "off-in-update" { app.setLocation(true) }
            let before = CLLocationManager.instances.count
            var nested = false
            var starts = 0, requests = 0
            @MainActor func total(_ count: (CLLocationManager) -> Int) -> Int { CLLocationManager.instances.map(count).reduce(0, +) }
            let subscription = app.objectWillChange.sink { _ in
                guard !nested, scenario != "on-after-off-state" || app.locationState == "Off",
                      !["off-in-start", "off-in-request"].contains(scenario) || CLLocationManager.instances.count > before else { return }
                nested = true
                app.setLocation(nestedOn)
                starts = total(\.starts)
                requests = total(\.requests)
            }
            if nestedOn { app.setLocation(false) }
            else if scenario == "off-in-update" { app.locationManager(CLLocationManager.instances.last!, didUpdateLocations: [CLLocation()]) }
            else { app.setLocation(true) }
            check(nested && app.locationEnabled == nestedOn && (app.locationState == "Off") != nestedOn, "OLDER_CHOICE_OVERWROTE_A_NEWER_ONE", scenario)
            check(total(\.starts) == starts && total(\.requests) == requests, "LOCATION_WORK_AFTER_A_NEWER_CHOICE", scenario)
            check(CLLocationManager.instances.filter { $0.delegate != nil }.count == (nestedOn ? 1 : 0), "DELEGATE_DOES_NOT_FOLLOW_THE_CHOICE", scenario)
            subscription.cancel()
            app.setLocation(false)
        }
    },

    // MARK: Stored setting
    "root-switch": {
        let test = Fixture(), root = Root(test.app)
        root.set(true)
        root.echo()
        check(root.audioEnabled && test.app.audioEnabled, "ON_NOT_STORED")
        root.set(false)
        root.echo()
        check(!root.audioEnabled && !test.app.audioEnabled, "OFF_NOT_STORED")
        await test.close()
    },
    "root-nested": {
        // A nested choice must be the one that is stored, or its echo undoes it.
        for scenario in ["off-in-on", "on-in-off", "off-while-playing-is-shown"] {
            let test = Fixture(), root = Root(test.app)
            let latest = scenario == "on-in-off"
            if latest { root.set(true) }
            var nested = false
            let subscription = test.app.objectWillChange.sink { _ in
                guard !nested, scenario == "off-while-playing-is-shown" ? test.playing : test.app.audioEnabled != latest else { return }
                nested = true
                root.set(latest)
            }
            root.set(!latest)
            await until("NESTED_CHOICE_MISSING") { nested }
            subscription.cancel()
            check(root.audioEnabled == latest, "OLDER_CHOICE_STORED", scenario)
            root.echo()
            check(test.app.audioEnabled == latest, "STORED_CHOICE_UNDID_A_NEWER_ONE", scenario)
            await test.close()
        }
    }
]
