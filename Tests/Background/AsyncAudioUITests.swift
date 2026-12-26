import XCTest

/// The audio switch on the actual audio APIs of an iOS Simulator. It does not show how a
/// device, SideStore or LiveContainer behaves.
final class AsyncAudioUITests: XCTestCase {
    private let playing = "Playing silent WAV continuously"

    /// Every test starts with audio and location Off, whatever an earlier one has stored.
    @MainActor private func launch() -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate() }
        app.launch()
        open("Background", app)
        for name in ["Loop silent WAV", "Continuous location"] {
            let setting = toggle(name, app)
            XCTAssertTrue(waitUntil { setting.exists }, "\(name) is missing")
            // A stored On may be applied a moment after the launch.
            if waitUntil(2, { setting.value as? String == "1" }) { choose("0", setting) }
        }
        expect("Off", app)
        return app
    }
    @MainActor private func open(_ name: String, _ app: XCUIApplication) {
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(waitUntil { tab.exists }, "The tab \(name) is missing")
        tab.tap(until: { tab.isSelected })
    }
    @MainActor private func toggle(_ name: String, _ app: XCUIApplication) -> XCUIElement {
        app.switches[name].switches.element(boundBy: 0)
    }
    @MainActor private func expect(_ text: String, _ app: XCUIApplication, line: UInt = #line) {
        let state = app.staticTexts["background.audioState"]
        XCTAssertTrue(waitUntil { state.exists }, "The audio state is missing", line: line)
        XCTAssertTrue(waitUntil { state.label == text }, "Audio shows \(state.label), not \(text)", line: line)
    }
    @MainActor private func choose(_ value: String, _ setting: XCUIElement, line: UInt = #line) {
        setting.tap(until: { setting.value as? String == value }, line: line)
    }

    /// One delivered tap must change intent and playback, without a compensating tap.
    @MainActor func testSingleTapChangesPlayback() {
        let app = launch(), audio = toggle("Loop silent WAV", app)
        for wanted in ["1", "0"] {
            XCTAssertTrue(waitUntil { audio.isHittable && audio.value as? String != wanted })
            audio.tap()
            XCTAssertTrue(waitUntil { audio.value as? String == wanted }, "One tap must change audio intent")
            expect(wanted == "1" ? playing : "Off", app)
        }
    }

    @MainActor func testSwitchStartsAndStopsPlayback() {
        let app = launch(), audio = toggle("Loop silent WAV", app)
        for _ in 0..<3 {
            choose("1", audio)
            expect(playing, app)
            choose("0", audio)
            expect("Off", app)
        }
        choose("1", audio)
        expect(playing, app)
        XCTAssertEqual(toggle("Continuous location", app).value as? String, "0")
        capture("background-audio-playing")
        choose("0", audio)
        expect("Off", app)
    }

    @MainActor func testLastOfManyChoicesHolds() {
        let app = launch(), audio = toggle("Loop silent WAV", app)
        for wanted in ["1", "0"] {
            for _ in 0..<5 { audio.tap() }
            // iOS can have ignored one of the taps.
            if !waitUntil(2, { audio.value as? String == wanted }) { choose(wanted, audio) }
            expect(wanted == "1" ? playing : "Off", app)
        }
        open("Server", app)
        open("Background", app)
        expect("Off", app)
        XCTAssertEqual(audio.value as? String, "0")
    }

    @MainActor func testChoiceSurvivesRelaunch() {
        let app = launch(), audio = toggle("Loop silent WAV", app)
        choose("1", audio)
        expect(playing, app)
        capture("background-audio-before-relaunch")
        app.terminate()
        app.launch()
        open("Background", app)
        expect(playing, app)
        XCTAssertEqual(audio.value as? String, "1")
        choose("0", audio)
        expect("Off", app)
        capture("background-audio-off")
        app.terminate()
        app.launch()
        open("Background", app)
        expect("Off", app)
        XCTAssertFalse(waitUntil(2) { audio.value as? String == "1" }, "A stored Off came back as On")
    }

    @MainActor func testPlaybackContinuesBehindTheHomeScreen() {
        let app = launch(), audio = toggle("Loop silent WAV", app)
        choose("1", audio)
        expect(playing, app)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 90), "State \(app.state.rawValue), not background")
        XCTAssertFalse(app.wait(for: .runningBackgroundSuspended, timeout: 5), "iOS suspended the app")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 90))
        expect(playing, app)
        XCTAssertEqual(audio.value as? String, "1")
        choose("0", audio)
        expect("Off", app)
    }

    @MainActor func testBestEffortIsNamedOnlyInsideAnotherApp() {
        let app = launch(), audio = toggle("Loop silent WAV", app), limit = app.staticTexts["background.audioHost"]
        XCTAssertFalse(limit.exists, "The app takes its own process for that of another app")
        app.terminate()
        app.launchEnvironment["LC_HOME_PATH"] = "/" // LiveContainer sets it for its guests.
        app.launch()
        open("Background", app)
        XCTAssertTrue(waitUntil { limit.exists }, "The line about best effort is missing")
        XCTAssertEqual(limit.label, "Running inside another app: playback is best effort.")
        choose("1", audio)
        expect(playing, app)
        capture("background-audio-inside-another-app")
        choose("0", audio)
        expect("Off", app)
    }

    @MainActor func testLocationTextNamesIOSSettings() {
        let app = launch()
        let text = app.staticTexts["Allow location access in iOS Settings. Precise Location is not required."]
        for _ in 0..<4 where !text.waitForExistence(timeout: 2) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(waitUntil { text.exists }, "The text about iOS Settings is missing")
        capture("background-location-text")
    }
}
