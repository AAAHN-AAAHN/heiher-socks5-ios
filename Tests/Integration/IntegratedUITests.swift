import CoreLocation
import UIKit
import XCTest

/// What only the complete app shows: its four tabs, its services at work together, and all of them again in a new
/// process. The receiver on UDP port 7 of the host is udp_echo_receiver.py; the Simulator shares the host's network.
final class IntegratedUITests: XCTestCase {
    private let tabs = ["Statistics", "Server", "Background", "Settings"]

    @MainActor func testEveryTabInBothOrientationsAndInANewProcess() {
        let app = launch()
        // An iPad has its tabs outside of a tab bar. There the place and the screen of a tab are checked, not its mark.
        let bar = app.tabBars.buttons.allElementsBoundByIndex.map { $0.label }, places = tabs.map { app.tab($0).frame.minX }
        XCTAssertTrue(bar.isEmpty || bar == tabs, "The tab bar shows \(bar)")
        XCTAssertTrue(zip(places, places.dropFirst()).allSatisfy(<), "The tabs are at \(places)")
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
            XCTAssertTrue(waitUntil { shows(tab, in: app) && (bar.isEmpty || app.tab(tab).isSelected) }, "\(tab) was the last tab")
        }
    }

    @MainActor func testServicesWorkTogetherAndReturnInANewProcess() throws {
        // A new Simulator has no position to report.
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 37.33, longitude: -122.01))
        let app = launch()
        let audio = app.staticTexts["background.audioState"], echo = app.staticTexts["background.udpEcho.state"]
        let location = app.staticTexts["Continuous location active"]
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow While Using App"]
        set("Loop silent WAV", on: true, in: app)
        set("Periodic UDP Echo", on: true, in: app)
        setServer(running: true, in: app)
        try expectDatagrams()
        open("Statistics", in: app)
        // The table of the destination. The app's own connection to the server has another one, for ::1.
        let table = app.staticTexts.matching(NSPredicate(format: "label == '127.0.0.1'")).firstMatch
        XCTAssertTrue(waitUntil { table.exists })
        let volume = app.staticTexts[table.identifier + "-usage-sum"], shown = volume.label
        XCTAssertTrue(waitUntil { volume.label != shown }, "The table follows the traffic of Echo")
        capture("statistics-during-echo")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 90))
        Thread.sleep(forTimeInterval: 15)
        try expectDatagrams("Playback keeps the app at work behind the Home Screen")
        app.activate()

        // A system permission alert can cover the app immediately after the switch changes.
        // Deliver one tap, handle that alert, then verify the same switch and location state.
        if !app.navigationBars["Background"].exists { open("Background", in: app) }
        let locationRow = app.switches["Continuous location"]
        reveal(locationRow, in: app)
        let locationSwitch = locationRow.switches.firstMatch.exists ? locationRow.switches.firstMatch : locationRow
        XCTAssertTrue(waitUntil { locationSwitch.isEnabled && locationSwitch.value as? String == "0" })
        locationSwitch.tap()
        XCTAssertTrue(waitUntil { allow.exists }, "The first use asks for permission")
        capture("location-permission")
        allow.tap(until: { !allow.exists })
        XCTAssertTrue(waitUntil { locationSwitch.isEnabled && locationSwitch.value as? String == "1" },
                      "The location switch stays on after permission")
        XCTAssertTrue(waitUntil { location.exists }, "Location updates arrive")

        relaunch(app)
        XCTAssertTrue(waitUntil { serverAnswers() })
        try expectDatagrams("A new process continues with the saved choices")
        open("Background", in: app)
        XCTAssertTrue(waitUntil { audio.label == "Playing silent WAV continuously" }, audio.label)
        XCTAssertTrue(waitUntil { location.exists }, "A new process has the permission and goes on")
        XCTAssertFalse(allow.exists)
        let count = reads(in: app)
        XCTAssertGreaterThan(count, 0, "The screen shows the number of reads")
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 40.71, longitude: -74.01))
        XCTAssertTrue(waitUntil { reads(in: app) > count }, "Another position is another read")
        capture("background-audio-and-location-on")
        reveal(echo, in: app)
        XCTAssertTrue(waitUntil { echo.label == "Sending UDP Echo" }, echo.label)
        capture("background-echo-on")

        set("Loop silent WAV", on: false, in: app)
        try expectDatagrams("Echo does not depend on audio")
        set("Loop silent WAV", on: true, in: app)
        setServer(running: false, in: app)
        open("Background", in: app)
        XCTAssertTrue(waitUntil { audio.label == "Playing silent WAV continuously" }, "Audio does not depend on the server")
        XCTAssertTrue(waitUntil { location.exists }, "Location does not depend on the server")
        reveal(echo, in: app)
        XCTAssertTrue(waitUntil { echo.label == "Waiting for SOCKS5 server" }, echo.label)
        // Datagrams on their way, then more than two periods.
        Thread.sleep(forTimeInterval: 0.5)
        let last = try datagrams()
        Thread.sleep(forTimeInterval: 2.5)
        XCTAssertEqual(try datagrams(), last, "No datagram without a server")
        set("Continuous location", on: false, in: app)
        XCTAssertTrue(waitUntil { !location.exists })
    }

    // MARK: Common states

    /// A stopped server, everything on the Background tab Off, and Echo set to a destination on this computer.
    /// Its period stays at one second.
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
        let destinations = app.textFields.matching(identifier: "background.udpEcho.destinations").firstMatch
        reveal(destinations, in: app)
        if destinations.value as? String != "127.0.0.1" {
            destinations.enter("127.0.0.1")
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
        XCTAssertTrue(waitUntil { serverRefuses() }, "The server ends with its process")
        app.launch()
    }

    // MARK: Actions

    @MainActor private func open(_ tab: String, in app: XCUIApplication) {
        let row = app.tab(tab)
        let button: XCUIElement
        if UIDevice.current.userInterfaceIdiom == .pad {
            // The floating iPad tab can expose a Button inside a same-label Button container.
            let child = row.buttons[tab].firstMatch
            button = child.exists ? child : row
        } else {
            button = row
        }
        XCTAssertTrue(waitUntil { button.exists && button.isHittable })
        button.tap(until: { shows(tab, in: app) })
    }

    @MainActor private func shows(_ tab: String, in app: XCUIApplication) -> Bool {
        tab == "Server" ? app.buttons["Start"].exists : app.navigationBars[tab].exists
    }

    /// Only in portrait. In landscape a swipe on the app does not move its form.
    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for swipe in 0..<16 {
            if element.exists && element.isHittable { return }
            if swipe < 8 { app.swipeUp(velocity: .slow) } else { app.swipeDown(velocity: .slow) }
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
        XCTAssertTrue(waitUntil { stop.isEnabled == running && start.isEnabled != running && (running ? serverAnswers() : serverRefuses()) })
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

    /// The number in the row "Reads", whether its two texts are one element or two.
    @MainActor private func reads(in app: XCUIApplication) -> Int {
        func texts(of element: XCUIElementSnapshot) -> [String] {
            [element.label, element.value as? String ?? ""] + element.children.flatMap { texts(of: $0) }
        }
        let screen = ((try? app.snapshot()).map { texts(of: $0) } ?? []).filter { !$0.isEmpty }.joined(separator: " ")
        let row = screen.range(of: "Reads,? [0-9]+", options: .regularExpression).map { screen[$0] } ?? ""
        return Int(row.filter { $0.isNumber }) ?? 0
    }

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
