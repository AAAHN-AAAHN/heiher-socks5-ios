import UIKit
import XCTest

/// The actual Server screen and engine, alone or as one tab of an app that also saves its settings.
final class ServerControlUITests: XCTestCase {
    private let refusal = "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535. Then press Start."

    @MainActor func testOnlyStartRunsACorrectedConfiguration() {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        let port = app.textFields.element(boundBy: 2)
        enter("99999", in: port, of: app)
        reveal(start, in: app)
        start.tap(until: { app.staticTexts[refusal].exists && start.isEnabled && stop.isEnabled })
        capture("server-refused-port")
        enter("1080", in: port, of: app)
        XCTAssertFalse(waitUntil(2) { !serverRefuses() }, "Correcting the port must not start the server")
        XCTAssertTrue(app.staticTexts[refusal].exists && port.isEnabled)
        reveal(start, in: app)
        capture("server-corrected-port-still-stopped")
        start.tap(until: { !start.isEnabled })
        expectServer(in: app, "Start must run the corrected settings")
        stop.tap(until: { start.isEnabled && serverRefuses() })
    }

    /// An enabled button's single action must reach the real listener in either orientation.
    @MainActor func testSingleTapStartsAndStopsInBothOrientations() {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            reveal(start, in: app)
            XCTAssertTrue(waitUntil { start.isEnabled && start.isHittable })
            start.tap()
            expectServer(on: ["127.0.0.1", "::1"], in: app, "One Start tap must open the listener")
            reveal(stop, in: app)
            XCTAssertTrue(waitUntil { stop.isEnabled && stop.isHittable })
            stop.tap()
            XCTAssertTrue(waitUntil { start.isEnabled && !stop.isEnabled && serverRefuses() && serverRefuses("::1") },
                          "One Stop tap must close both listeners")
        }
    }

    @MainActor func testStartAndStopInBothOrientations() {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        XCTAssertEqual(app.textFields.count, 9)
        XCTAssertEqual(app.secureTextFields.count, 1)
        /// A running server locks everything except Stop.
        @MainActor func shows(_ status: String, running: Bool) -> Bool {
            app.staticTexts[status].exists && stop.isEnabled == running
                && (app.textFields.allElementsBoundByIndex + app.secureTextFields.allElementsBoundByIndex
                    + [app.switches["Listen IPv6 only"].firstMatch, start]).allSatisfy { $0.isEnabled != running }
        }
        for (name, orientation) in [("portrait", UIDeviceOrientation.portrait), ("landscape", .landscapeLeft)] {
            XCUIDevice.shared.orientation = orientation
            reveal(start, in: app)
            XCTAssertTrue(waitUntil { start.isEnabled && !stop.isEnabled && stop.isHittable })
            start.tap(until: { !start.isEnabled })
            expectServer(on: ["127.0.0.1", "::1"], in: app, "The listener serves IPv4 and IPv6")
            XCTAssertTrue(waitUntil { shows("Running", running: true) })
            capture("server-running-\(name)")
            stop.tap(until: { !stop.isEnabled })
            XCTAssertTrue(waitUntil { shows("Stopped", running: false) })
            XCTAssertTrue(serverRefuses() && serverRefuses("::1"), "Stopped means that the port is free")
            capture("server-stopped-\(name)")
        }
    }

    @MainActor func testIPv6OnlyRefusesIPv4() {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        let ipv6Only = app.switches["Listen IPv6 only"].firstMatch
        for enabled in [true, false] {
            reveal(ipv6Only, in: app)
            ipv6Only.tap(until: { ipv6Only.value as? String == (enabled ? "1" : "0") })
            reveal(start, in: app)
            start.tap(until: { !start.isEnabled })
            expectServer(on: enabled ? ["::1"] : ["::1", "127.0.0.1"], in: app, "The listener serves the chosen addresses")
            XCTAssertTrue(!enabled || serverRefuses(), "IPv6 only refuses IPv4")
            stop.tap(until: { start.isEnabled && serverRefuses("::1") })
        }
    }

    /// A new process has the options and the server that the app has saved, otherwise the defaults and no server.
    @MainActor func testOptionsAndServerOfANewProcess() {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"], settings = app.tab("Settings")
        let workers = app.textFields.element(boundBy: 0), saves = settings.exists
        enter("2", in: workers, of: app)
        reveal(start, in: app)
        start.tap(until: { !start.isEnabled })
        expectServer(in: app, "Start must run the edited settings")
        if saves {
            // Only the Settings tab shows whether a change still waits for its save.
            XCTAssertTrue(waitUntil { settings.isHittable })
            settings.tap(until: { app.buttons["Export JSON"].exists && !app.staticTexts["Saving changes..."].exists })
        }
        app.terminate()
        XCTAssertTrue(waitUntil { serverRefuses() }, "The server must end with its process")
        app.launch()
        if saves {
            expectServer(in: app, "A saved Start must run again")
            let server = app.tab("Server")
            XCTAssertTrue(waitUntil { server.exists })
            server.tap(until: { workers.exists })
        } else {
            XCTAssertFalse(waitUntil(2) { !serverRefuses() }, "Without a saved Start no server may run")
        }
        XCTAssertTrue(waitUntil { workers.exists && workers.value as? String == (saves ? "2" : "4") },
                      "A new process must have the saved options or the defaults")
        XCTAssertTrue(waitUntil { stop.isEnabled == saves && start.isEnabled != saves })
    }

    // MARK: Common start state

    /// The Server screen of a stopped server that listens on port 1080 of every address.
    @MainActor private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate(); XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"], tab = app.tab("Server")
        XCTAssertTrue(waitUntil { start.exists || tab.exists })
        if tab.exists { tab.tap(until: { tab.isSelected }) }
        // Neither button is enabled while saved settings are being read.
        XCTAssertTrue(waitUntil { start.exists && (start.isEnabled || stop.isEnabled) })
        if stop.isEnabled {
            reveal(stop, in: app)
            stop.tap(until: { !stop.isEnabled })
        }
        XCTAssertTrue(waitUntil { start.isEnabled && !stop.isEnabled && serverRefuses() })
        let fields = app.textFields
        for (index, text) in [(1, "::"), (2, "1080")] where fields.element(boundBy: index).value as? String != text {
            enter(text, in: fields.element(boundBy: index), of: app)
        }
        let ipv6Only = app.switches["Listen IPv6 only"].firstMatch
        if ipv6Only.value as? String == "1" {
            reveal(ipv6Only, in: app)
            ipv6Only.tap(until: { ipv6Only.value as? String == "0" })
        }
        return app
    }

    // MARK: Actions and observations

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication, upward: Bool = true) {
        let form = app.scrollViews.firstMatch
        for _ in 0..<12 {
            if element.exists && element.isHittable { return }
            if upward { form.swipeUp() } else { form.swipeDown() }
        }
        XCTAssertTrue(element.exists && element.isHittable, "Scrolling must reach \(element)")
    }

    @MainActor private func enter(_ text: String, in field: XCUIElement, of app: XCUIApplication) {
        reveal(field, in: app, upward: false)
        field.enter(text)
    }
}
