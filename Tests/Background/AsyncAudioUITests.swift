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
            XCTAssertTrue(setting.waitForExistence(timeout: 10), "\(name) is missing")
            // A stored On may be applied a moment after the launch.
            if wait(setting, "value == '1'", timeout: 2) { setting.tap() }
            expectValue("0", of: setting)
        }
        expect("Off", app)
        return app
    }
    /// Another version of the app may have other tabs, or none.
    @MainActor private func open(_ name: String, _ app: XCUIApplication) {
        let tab = app.tabBars.buttons[name]
        if tab.waitForExistence(timeout: 10) { tab.tap() }
    }
    @MainActor private func toggle(_ name: String, _ app: XCUIApplication) -> XCUIElement {
        app.switches[name].switches.element(boundBy: 0)
    }
    @MainActor private func wait(_ element: XCUIElement, _ condition: String, timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: condition), object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
    @MainActor private func expect(_ text: String, _ app: XCUIApplication, line: UInt = #line) {
        let state = app.staticTexts["background.audioState"]
        XCTAssertTrue(state.waitForExistence(timeout: 10), "The audio state is missing", line: line)
        if !wait(state, "label == '\(text)'", timeout: 10) { XCTFail("Audio shows \(state.label), not \(text)", line: line) }
    }
    /// A tap returns before the app has to have handled it.
    @MainActor private func expectValue(_ value: String, of setting: XCUIElement, line: UInt = #line) {
        XCTAssertTrue(wait(setting, "value == '\(value)'", timeout: 10), "The switch does not show \(value)", line: line)
    }
    @MainActor private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor func testSwitchStartsAndStopsPlayback() {
        let app = launch(), audio = toggle("Loop silent WAV", app)
        for _ in 0..<3 {
            audio.tap()
            expectValue("1", of: audio)
            expect(playing, app)
            audio.tap()
            expectValue("0", of: audio)
            expect("Off", app)
        }
        audio.tap()
        expect(playing, app)
        XCTAssertEqual(toggle("Continuous location", app).value as? String, "0")
        screenshot("background-audio-playing")
        audio.tap()
        expect("Off", app)
    }

    @MainActor func testLastOfManyChoicesHolds() {
        let app = launch(), audio = toggle("Loop silent WAV", app)
        for _ in 0..<5 { audio.tap() }
        expectValue("1", of: audio)
        expect(playing, app)
        for _ in 0..<5 { audio.tap() }
        expectValue("0", of: audio)
        open("Server", app)
        open("Background", app)
        XCTAssertEqual(audio.value as? String, "0")
        expect("Off", app)
    }

    @MainActor func testChoiceSurvivesRelaunch() {
        let app = launch(), audio = toggle("Loop silent WAV", app)
        audio.tap()
        expect(playing, app)
        screenshot("background-audio-before-relaunch")
        app.terminate()
        app.launch()
        open("Background", app)
        expect(playing, app)
        XCTAssertEqual(audio.value as? String, "1")
        audio.tap()
        expect("Off", app)
        screenshot("background-audio-off")
        app.terminate()
        app.launch()
        open("Background", app)
        expect("Off", app)
        XCTAssertFalse(wait(audio, "value == '1'", timeout: 2), "A stored Off came back as On")
    }

    @MainActor func testPlaybackContinuesBehindTheHomeScreen() {
        let app = launch(), audio = toggle("Loop silent WAV", app)
        audio.tap()
        expect(playing, app)
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "The app did not stay in the background")
        XCTAssertFalse(app.wait(for: .runningForeground, timeout: 5))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        expect(playing, app)
        XCTAssertEqual(audio.value as? String, "1")
        audio.tap()
        expect("Off", app)
    }

    @MainActor func testBestEffortIsNamedOnlyInsideAnotherApp() {
        let app = launch(), audio = toggle("Loop silent WAV", app), limit = app.staticTexts["background.audioHost"]
        XCTAssertFalse(limit.exists, "The app takes its own process for that of another app")
        app.terminate()
        app.launchEnvironment["LC_HOME_PATH"] = "/" // LiveContainer sets it for its guests.
        app.launch()
        open("Background", app)
        XCTAssertTrue(limit.waitForExistence(timeout: 10), "The line about best effort is missing")
        XCTAssertEqual(limit.label, "Running inside another app: playback is best effort.")
        audio.tap()
        expect(playing, app)
        screenshot("background-audio-inside-another-app")
        audio.tap()
        expect("Off", app)
    }

    @MainActor func testLocationTextNamesIOSSettings() {
        let app = launch()
        let text = app.staticTexts["Allow location access in iOS Settings. Precise Location is not required."]
        for _ in 0..<4 where !text.waitForExistence(timeout: 2) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(text.exists, "The text about iOS Settings is missing")
        screenshot("background-location-text")
    }
}
