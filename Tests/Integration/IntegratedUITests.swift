import CoreLocation
import UIKit
import XCTest

/// What only the complete app shows: its four tabs, its services at work together, and all of them again in a new
/// process. The receiver on UDP port 7 of the host is udp_echo_receiver.py; the Simulator shares the host's network.
final class IntegratedUITests: XCTestCase {
    private let tabs = ["Statistics", "Server", "Background", "Settings"]

    @MainActor func testEveryTabInBothOrientationsAndInANewProcess() {
        let app = launch()
        XCTAssertEqual(app.tabBars.buttons.allElementsBoundByIndex.map { $0.label }, tabs, "The order of the tabs")
        for (name, orientation) in [("portrait", UIDeviceOrientation.portrait), ("landscape", .landscapeLeft)] {
            XCUIDevice.shared.orientation = orientation
            for tab in tabs {
                open(tab, in: app)
                capture("\(tab.lowercased())-\(name)")
            }
        }
        for tab in tabs {
            open(tab, in: app)
            relaunch(app)
            XCTAssertTrue(waitUntil { shows(tab, in: app) && app.tabBars.buttons[tab].isSelected }, "\(tab) was the last tab")
        }
    }

    @MainActor func testServicesWorkTogetherAndReturnInANewProcess() throws {
        let app = launch()
        let audio = app.staticTexts["background.audioState"], echo = app.staticTexts["background.udpEcho.state"]
        set("Loop silent WAV", on: true, in: app)
        set("Periodic UDP Echo", on: true, in: app)
        setServer(running: true, in: app)
        try expectDatagrams()
        open("Statistics", in: app)
        // The table holds both ends of the app's own connection and the replies of the destination.
        let table = app.staticTexts.matching(NSPredicate(format: "label == '127.0.0.1'")).firstMatch
        XCTAssertTrue(waitUntil { table.exists })
        let volume = app.staticTexts[table.identifier + "-usage-sum"], shown = volume.label
        XCTAssertTrue(waitUntil { volume.label != shown }, "The table follows the traffic of Echo")
        capture("statistics-during-echo")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        Thread.sleep(forTimeInterval: 15)
        try expectDatagrams("Playback keeps the app at work behind the Home Screen")
        app.activate()

        relaunch(app)
        XCTAssertTrue(waitUntil { serverAnswers() })
        try expectDatagrams("A new process continues with the saved choices")
        open("Background", in: app)
        XCTAssertTrue(waitUntil { audio.label == "Playing silent WAV continuously" }, audio.label)
        reveal(echo, in: app)
        XCTAssertTrue(waitUntil { echo.label == "Sending UDP Echo" }, echo.label)
        capture("background-everything-on")

        set("Loop silent WAV", on: false, in: app)
        try expectDatagrams("Echo does not depend on audio")
        set("Loop silent WAV", on: true, in: app)
        setServer(running: false, in: app)
        open("Background", in: app)
        XCTAssertTrue(waitUntil { audio.label == "Playing silent WAV continuously" }, "Audio does not depend on the server")
        reveal(echo, in: app)
        XCTAssertTrue(waitUntil { echo.label == "Waiting for SOCKS5 server" }, echo.label)
        Thread.sleep(forTimeInterval: 0.5)
        let last = try datagrams()
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(try datagrams(), last, "No datagram without a server")
    }

    @MainActor func testLocationAsksOnceAndRuns() {
        // A new Simulator has no position to report.
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 37.33, longitude: -122.01))
        let app = launch()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = system.alerts.buttons["Allow While Using App"]
        set("Continuous location", on: true, in: app)
        XCTAssertTrue(waitUntil { allow.exists }, "The first use asks for permission")
        capture("location-permission")
        let active = app.staticTexts["Continuous location active"]
        allow.tap(until: { !allow.exists })
        XCTAssertTrue(waitUntil { active.exists }, "Location updates arrive")
        capture("background-location-on")
        relaunch(app)
        XCTAssertTrue(waitUntil { active.exists }, "A new process has the permission and goes on")
        XCTAssertFalse(allow.exists)
        set("Continuous location", on: false, in: app)
        XCTAssertTrue(waitUntil { !active.exists })
    }

    // MARK: Common states

    /// A stopped server, everything on the Background tab Off, and Echo set to a destination on this computer.
    @MainActor private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
        }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        setServer(running: false, in: app)
        for name in ["Loop silent WAV", "Continuous location", "Periodic UDP Echo"] { set(name, on: false, in: app) }
        for (field, text) in [("destinations", "127.0.0.1"), ("period", "200")] {
            let input = app.textFields.matching(identifier: "background.udpEcho." + field).firstMatch
            reveal(input, in: app)
            if input.value as? String == text { continue }
            input.enter(text)
            let done = app.buttons["background.udpEcho.done"]
            done.tap(until: { !done.exists })
        }
        return app
    }

    /// A new process with what the old one has saved.
    @MainActor private func relaunch(_ app: XCUIApplication) {
        // The file is written within moments of a choice.
        Thread.sleep(forTimeInterval: 2)
        app.terminate()
        XCTAssertTrue(waitUntil { !serverAnswers() }, "The server ends with its process")
        app.launch()
    }

    // MARK: Actions

    @MainActor private func open(_ tab: String, in app: XCUIApplication) {
        let button = app.tabBars.buttons[tab]
        XCTAssertTrue(waitUntil { button.exists && button.isHittable })
        button.tap(until: { button.isSelected && shows(tab, in: app) })
    }

    @MainActor private func shows(_ tab: String, in app: XCUIApplication) -> Bool {
        tab == "Server" ? app.buttons["Start"].exists : app.navigationBars[tab].exists
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        let form = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
        for swipe in 0..<16 where !(element.exists && element.isHittable) {
            if swipe < 8 { form.swipeUp(velocity: .slow) } else { form.swipeDown(velocity: .slow) }
        }
        XCTAssertTrue(element.exists && element.isHittable, "Not reachable: \(element)")
    }

    @MainActor private func setServer(running: Bool, in app: XCUIApplication) {
        open("Server", in: app)
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        // Neither is enabled before the saved settings have been read.
        XCTAssertTrue(waitUntil { start.isEnabled || stop.isEnabled })
        let button = running ? start : stop
        reveal(button, in: app)
        if button.isEnabled { button.tap(until: { stop.isEnabled == running && start.isEnabled != running }) }
        XCTAssertTrue(waitUntil { stop.isEnabled == running && start.isEnabled != running && serverAnswers() == running })
    }

    @MainActor private func set(_ name: String, on: Bool, in app: XCUIApplication) {
        if !app.navigationBars["Background"].exists { open("Background", in: app) }
        let row = app.switches[name]
        reveal(row, in: app)
        let control = row.switches.firstMatch.exists ? row.switches.firstMatch : row
        let value = on ? "1" : "0"
        if control.value as? String != value { control.tap(until: { control.value as? String == value }) }
    }

    // MARK: Observations

    private func expectDatagrams(_ message: String = "", line: UInt = #line) throws {
        let before = try datagrams()
        XCTAssertTrue(waitUntil { (try? datagrams()).map { $0 >= before + 5 } ?? false }, message, line: line)
    }

    /// The datagrams that have reached 127.0.0.1.
    private func datagrams() throws -> Int {
        struct Received: Decodable { let valid: Bool, counts: [String: Int] }
        let port = try XCTUnwrap(UInt16(ProcessInfo.processInfo.environment["UDP_ECHO_FIXTURE_PORT"] ?? ""))
        let answer = try JSONDecoder().decode(Received.self, from: Data(ask(port: port, Array("snapshot\n".utf8), limit: 4096, seconds: 30)))
        XCTAssertTrue(answer.valid)
        return try XCTUnwrap(answer.counts["4"])
    }
}
