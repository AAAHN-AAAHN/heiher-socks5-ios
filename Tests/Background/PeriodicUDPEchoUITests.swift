import UIKit
import XCTest

/// The Echo section of the Background tab with the app's own server and the receiver on UDP port 7 of the
/// host, udp_echo_receiver.py. The Simulator shares the network of the host.
final class PeriodicUDPEchoUITests: XCTestCase {
    /// Separately verify one actual on/off action, not the eventual result of repeated taps.
    @MainActor func testSingleTapChangesEcho() throws {
        let screen = try prepare(destinations: "127.0.0.1", period: "200")
        screen.setServer(running: true)
        screen.showBackground()
        screen.expectEcho(false)
        screen.echo.tap()
        screen.expectEcho(true)
        try expectDatagrams(["4": 3])
        screen.expectState("Sending UDP Echo")
        screen.expectEcho(true)
        screen.echo.tap()
        screen.expectEcho(false)
        screen.expectState("Off")
        try expectNoDatagrams()
    }

    @MainActor func testSendsWhileTheServerRuns() throws {
        let screen = try prepare(destinations: "127.0.0.1,::1", period: "200")
        screen.setEcho(true)
        screen.expectState("Waiting for SOCKS5 server")
        XCTAssertEqual(screen.sent(), 0)
        try expectNoDatagrams()

        screen.setServer(running: true)
        try expectDatagrams(["4": 3, "6": 3])
        screen.showBackground()
        screen.expectState("Sending UDP Echo")
        XCTAssertTrue(waitUntil { screen.sent() > 0 })

        screen.setEcho(false)
        screen.expectState("Off")
        try expectNoDatagrams()
        let last = screen.sent()
        XCTAssertGreaterThan(last, 0, "The last count stays after Off")
        XCTAssertTrue(serverAnswers(), "Off must not stop the server")

        screen.setServer(running: false)
        screen.showBackground()
        XCTAssertEqual(screen.sent(), last)
        screen.setEcho(true)
        screen.expectState("Waiting for SOCKS5 server")
        XCTAssertEqual(screen.sent(), 0, "The count starts again with On")
    }

    @MainActor func testContinuesWithoutRepliesAndAfterServerRestart() throws {
        let screen = try prepare(destinations: "127.0.0.1,::1", period: "200")
        _ = try fixture("drop")
        screen.setServer(running: true)
        screen.showBackground()
        screen.setEcho(true)
        try expectDatagrams(["4": 10, "6": 10])
        screen.expectState("Sending UDP Echo")
        XCTAssertTrue(waitUntil { screen.sent() > 0 })
        let beforeStop = screen.sent()

        screen.setServer(running: false)
        screen.showBackground()
        screen.expectState("Waiting for SOCKS5 server")
        try expectNoDatagrams()
        let stopped = screen.sent()
        XCTAssertGreaterThanOrEqual(stopped, beforeStop)

        screen.setServer(running: true)
        try expectDatagrams(["4": 3, "6": 3])
        screen.showBackground()
        screen.expectState("Sending UDP Echo")
        XCTAssertTrue(waitUntil { screen.sent() > stopped }, "A new server continues the same count")
    }

    /// Echo also uses each valid list that appears while a text is typed. Here none does: no beginning of
    /// these addresses is an address, and an invalid first entry makes the whole list invalid.
    @MainActor func testUsesOnlyTheDestinationsOnScreen() throws {
        let screen = try prepare(destinations: "127.0.0.1", period: "200")
        screen.setServer(running: true)
        screen.showBackground()
        screen.setEcho(true)
        try expectDatagrams(["4": 3])
        screen.replace(screen.destinations, with: "0:0:0:0:0:0:0:1")
        try expectDatagrams(["6": 3])
        try expectNoDatagrams(family: "4")

        screen.replace(screen.destinations, with: "name,::1")
        screen.expectState("Enter numeric IPv4 or IPv6 addresses")
        try expectNoDatagrams()
        screen.replace(screen.destinations, with: "127.0.0.1")
        try expectDatagrams(["4": 3])
        screen.replace(screen.period, with: "0")
        screen.expectState("Period must be a positive integer")
        try expectNoDatagrams()
    }

    @MainActor func testKeepsInputAfterRelaunch() throws {
        let screen = try prepare(destinations: "127.0.0.1\n::1", period: "00200")
        for enabled in [true, false] {
            screen.setEcho(enabled)
            screen.expectState(enabled ? "Waiting for SOCKS5 server" : "Off")
            // The settings are written in the background.
            Thread.sleep(forTimeInterval: 2)
            screen.app.terminate()
            screen.app.launch()
            screen.showBackground()
            screen.expectEcho(enabled)
            screen.expectState(enabled ? "Waiting for SOCKS5 server" : "Off")
            screen.expectValue("127.0.0.1\n::1", of: screen.destinations)
            screen.expectValue("00200", of: screen.period)
            screen.expectTwoLines()
        }
    }

    @MainActor func testLayout() throws {
        let screen = try prepare(destinations: "127.0.0.1\n::1", period: "200")
        for landscape in [false, true] {
            XCUIDevice.shared.orientation = landscape ? .landscapeLeft : .portrait
            let name = landscape ? "landscape" : "portrait"
            screen.showBackground()
            capture("background-\(name)-top")
            screen.expectTwoLines()
            let parts = [("destinations", screen.destinations), ("period", screen.period), ("sent", screen.sentRow)]
            for (part, element) in parts {
                screen.reveal(element)
                capture("background-\(name)-\(part)")
            }
        }
    }

    // MARK: - Steps

    /// A test does not rely on what an earlier one left behind.
    @MainActor private func prepare(destinations: String, period: String) throws -> BackgroundScreen {
        continueAfterFailure = false
        let screen = BackgroundScreen()
        addTeardownBlock { @MainActor in
            screen.app.terminate()
            XCUIDevice.shared.orientation = .portrait
        }
        XCUIDevice.shared.orientation = .portrait
        _ = try fixture("reply")
        screen.app.launch()
        screen.setServer(running: false)
        screen.showBackground()
        screen.setEcho(false)
        screen.expectState("Off")
        screen.replace(screen.destinations, with: destinations)
        screen.replace(screen.period, with: period)
        return screen
    }

    /// Waits until this many more datagrams have arrived for each family.
    private func expectDatagrams(_ more: [String: Int], line: UInt = #line) throws {
        let before = try fixture("snapshot").counts
        var latest = before
        XCTAssertTrue(waitUntil {
            latest = (try? fixture("snapshot").counts) ?? latest
            return more.allSatisfy { latest[$0.key]! >= before[$0.key]! + $0.value }
        }, "\(before) grew only to \(latest)", line: line)
    }

    /// Waits for datagrams on their way, then watches for several periods.
    private func expectNoDatagrams(family: String? = nil, line: UInt = #line) throws {
        Thread.sleep(forTimeInterval: 0.5)
        let before = try fixture("snapshot").counts
        Thread.sleep(forTimeInterval: 1)
        let after = try fixture("snapshot").counts
        for (key, count) in before where family ?? key == key {
            XCTAssertEqual(after[key], count, "IPv" + key, line: line)
        }
    }

    private struct Received: Decodable { let valid: Bool, counts: [String: Int] }

    /// A command for the receiver: "reply", "drop" or "snapshot". It answers with what has arrived.
    private func fixture(_ command: String) throws -> Received {
        let port = try XCTUnwrap(UInt16(ProcessInfo.processInfo.environment["UDP_ECHO_FIXTURE_PORT"] ?? ""))
        let answer = try ask(port: port, Array((command + "\n").utf8), limit: 4096, seconds: 30)
        let received = try JSONDecoder().decode(Received.self, from: Data(answer))
        XCTAssertTrue(received.valid, "Every datagram is one zero byte")
        return received
    }
}

@MainActor
private struct BackgroundScreen {
    let app = XCUIApplication()

    var echo: XCUIElement {
        let row = app.switches["background.udpEcho.enabled"]
        let control = row.switches.firstMatch
        return control.exists ? control : row
    }
    var destinations: XCUIElement {
        app.textFields.matching(identifier: "background.udpEcho.destinations").firstMatch
    }
    var period: XCUIElement { app.textFields["background.udpEcho.period"] }
    var sentRow: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "background.udpEcho.sentCount").firstMatch
    }

    func reveal(_ element: XCUIElement, line: UInt = #line) {
        for swipe in 0..<16 {
            if element.exists && element.isHittable { return }
            let list = app.collectionViews.firstMatch, form = list.exists ? list : app.scrollViews.firstMatch
            if swipe < 8 { form.swipeUp(velocity: .slow) } else { form.swipeDown(velocity: .slow) }
        }
        XCTFail("Not reachable: \(element)", line: line)
    }

    private func select(tab: String) {
        let button = app.tabBars.buttons[tab]
        XCTAssertTrue(waitUntil { button.exists && button.isHittable }, tab)
        button.tap(until: { button.isSelected })
    }

    func showBackground() {
        select(tab: "Background")
        XCTAssertTrue(waitUntil { app.navigationBars["Background"].exists })
    }

    func setServer(running: Bool) {
        select(tab: "Server")
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        let control = running ? start : stop
        reveal(control)
        XCTAssertTrue(waitUntil { start.isEnabled != stop.isEnabled })
        if control.isEnabled { control.tap(until: { stop.isEnabled == running && start.isEnabled != running }) }
        XCTAssertTrue(waitUntil { (running ? serverAnswers() : serverRefuses()) })
    }

    /// Before the stored settings are loaded the switch is off and disabled.
    func expectEcho(_ enabled: Bool, line: UInt = #line) {
        reveal(echo, line: line)
        XCTAssertTrue(waitUntil { echo.isEnabled && echo.value as? String == (enabled ? "1" : "0") }, line: line)
    }

    func setEcho(_ enabled: Bool) {
        reveal(echo)
        XCTAssertTrue(waitUntil { echo.isEnabled })
        let value = enabled ? "1" : "0"
        if echo.value as? String != value { echo.tap(until: { echo.value as? String == value }) }
        expectEcho(enabled)
    }

    func replace(_ field: XCUIElement, with text: String, line: UInt = #line) {
        reveal(field, line: line)
        XCTAssertTrue(waitUntil { field.isEnabled }, line: line)
        if field.value as? String == text { return }
        let done = app.buttons["background.udpEcho.done"]       // Shown while a field has the focus.
        field.tap(until: { done.exists }, line: line)
        field.enter(text, line: line)
        done.tap(until: { !done.exists }, line: line)
    }

    func expectValue(_ value: String, of field: XCUIElement, line: UInt = #line) {
        reveal(field, line: line)
        XCTAssertTrue(waitUntil { field.value as? String == value },
                      "The field shows \(field.value ?? "nothing")", line: line)
    }

    /// Both lines of the list are visible. A line is about 20 points high.
    func expectTwoLines(line: UInt = #line) {
        reveal(destinations, line: line)
        XCTAssertTrue(waitUntil { destinations.frame.height > 33 },
                      "The field is \(destinations.frame.height) points high", line: line)
    }

    /// Waits for a state that begins with the text.
    func expectState(_ text: String, line: UInt = #line) {
        let state = app.staticTexts["background.udpEcho.state"]
        reveal(state, line: line)
        XCTAssertTrue(waitUntil { state.label.hasPrefix(text) }, state.label, line: line)
    }

    /// The number of the row "Sent".
    func sent(line: UInt = #line) -> UInt64 {
        reveal(sentRow, line: line)
        XCTAssertEqual(sentRow.label, "Sent", line: line)
        var count: UInt64?
        XCTAssertTrue(waitUntil {
            count = UInt64(sentRow.value as? String ?? "")
            return count != nil
        }, "The row shows \(sentRow.value ?? "nothing")", line: line)
        return count ?? 0
    }
}
