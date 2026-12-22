import Darwin
import UIKit
import XCTest

/// The actual Server screen and engine, alone or as one tab of an app that also saves its settings.
final class ServerControlUITests: XCTestCase {
    private let refusal = "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535."

    @MainActor func testOnlyStartRunsACorrectedConfiguration() {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        let port = app.textFields.element(boundBy: 2)
        enter("99999", in: port, of: app)
        reveal(start, in: app)
        start.tap()
        XCTAssertTrue(waitUntil { app.staticTexts[refusal].exists && start.isEnabled && stop.isEnabled })
        capture("server-refused-port")
        enter("1080", in: port, of: app)
        XCTAssertFalse(waitUntil(2) { listens("127.0.0.1") }, "Correcting the port must not start the server")
        XCTAssertTrue(app.staticTexts[refusal].exists && port.isEnabled)
        reveal(start, in: app)
        capture("server-corrected-port-still-stopped")
        start.tap()
        expectServer(in: app, "Start must run the corrected settings")
        stop.tap()
        XCTAssertTrue(waitUntil { start.isEnabled && !listens("127.0.0.1") })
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
            start.tap()
            expectServer(on: ["127.0.0.1", "::1"], in: app, "The listener serves IPv4 and IPv6")
            XCTAssertTrue(waitUntil { shows("Running", running: true) })
            capture("server-running-\(name)")
            stop.tap()
            XCTAssertTrue(waitUntil { shows("Stopped", running: false) })
            XCTAssertFalse(listens("127.0.0.1") || listens("::1"), "Stopped means that the port is free")
            capture("server-stopped-\(name)")
        }
    }

    @MainActor func testIPv6OnlyRefusesIPv4() {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        let ipv6Only = app.switches["Listen IPv6 only"].firstMatch
        for enabled in [true, false] {
            reveal(ipv6Only, in: app)
            ipv6Only.tap()
            XCTAssertTrue(waitUntil { ipv6Only.value as? String == (enabled ? "1" : "0") }, "One tap changes the option")
            reveal(start, in: app)
            start.tap()
            expectServer(on: ["::1"], in: app, "The listener always serves IPv6")
            XCTAssertEqual(waitUntil(2) { listens("127.0.0.1") }, !enabled)
            stop.tap()
            XCTAssertTrue(waitUntil { start.isEnabled && !listens("::1") })
        }
    }

    /// Without saved settings a new process starts with the defaults and without a server.
    @MainActor func testOptionsOfAnAppWithoutSettingsTabEndWithIt() {
        let app = launch()
        guard !app.tabBars.buttons["Settings"].exists else { return }
        let workers = app.textFields.element(boundBy: 0)
        enter("2", in: workers, of: app)
        reveal(app.buttons["Start"], in: app)
        app.buttons["Start"].tap()
        expectServer(in: app, "Start must run the edited settings")
        app.terminate()
        app.launch()
        XCTAssertTrue(waitUntil(10) { workers.exists && workers.value as? String == "4" }, "A new process has the defaults")
        XCTAssertFalse(waitUntil(2) { listens("127.0.0.1") })
        XCTAssertFalse(app.buttons["Stop"].isEnabled)
    }

    // MARK: Common start state

    /// The Server screen of a stopped server that listens on port 1080 of every address.
    @MainActor private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate(); XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"], tab = app.tabBars.buttons["Server"]
        XCTAssertTrue(waitUntil(10) { start.exists || tab.exists })
        if tab.exists { tab.tap() }
        // Neither button is enabled while saved settings are being read.
        XCTAssertTrue(waitUntil(10) { start.exists && (start.isEnabled || stop.isEnabled) })
        if stop.isEnabled {
            reveal(stop, in: app)
            stop.tap()
        }
        XCTAssertTrue(waitUntil { start.isEnabled && !stop.isEnabled && !listens("127.0.0.1") })
        let fields = app.textFields
        for (index, text) in [(1, "::"), (2, "1080")] where fields.element(boundBy: index).value as? String != text {
            enter(text, in: fields.element(boundBy: index), of: app)
        }
        let ipv6Only = app.switches["Listen IPv6 only"].firstMatch
        if ipv6Only.value as? String == "1" {
            reveal(ipv6Only, in: app)
            ipv6Only.tap()
            XCTAssertTrue(waitUntil { ipv6Only.value as? String == "0" })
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

    private func waitUntil(_ seconds: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < end
        return false
    }

    @MainActor private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    /// Every address must answer in time. A failure also tells what the greetings met, what the Server screen shows
    /// and how a later greeting ends. The later one explains the failure and cannot undo it.
    @MainActor private func expectServer(on hosts: [String] = ["127.0.0.1"], in app: XCUIApplication, _ rule: String,
                                         file: StaticString = #filePath, line: UInt = #line) {
        let began = Date()
        var greetings = 0, met: [String] = []
        let answered = waitUntil {
            let problems = hosts.compactMap { problem(with: $0) }.joined(separator: ", ")
            greetings += 1
            if met.last != problems { met.append(problems) }
            return problems.isEmpty
        }
        if answered { return }
        continueAfterFailure = true
        var screen = "The app is not in the foreground"
        if app.wait(for: .runningForeground, timeout: 1) {
            let tab = app.tabBars.buttons["Server"]
            if tab.exists && tab.isHittable { tab.tap() }
            let texts = app.staticTexts.matching(NSPredicate(format: "NOT label ENDSWITH ':'")).allElementsBoundByIndex
            screen = "The Server screen shows \(texts.map { $0.label })"
            capture("server-without-answer")
        }
        let later = hosts.map { problem(with: $0, limit: timeval(tv_sec: 5, tv_usec: 0)) ?? "\($0) answered" }
        continueAfterFailure = false
        XCTFail("\(rule). \(greetings) greetings: \(met.joined(separator: "; then ")). \(screen). "
            + "After \(Int(Date().timeIntervalSince(began))) s: \(later.joined(separator: ", "))", file: file, line: line)
    }

    private func listens(_ host: String) -> Bool { problem(with: host) == nil }

    /// Why a SOCKS5 greeting gets no answer, or nil. The text Running alone does not prove a listener.
    private func problem(with host: String, limit: timeval = timeval(tv_sec: 0, tv_usec: 250_000)) -> String? {
        func failed(_ step: String) -> String { "\(host) \(step): \(String(cString: strerror(errno)))" }
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_socktype = SOCK_STREAM
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "1080", &hints, &found) == 0, let address = found?.pointee else { return "\(host) is no address" }
        defer { freeaddrinfo(found) }
        let client = socket(address.ai_family, SOCK_STREAM, 0)
        guard client >= 0 else { return failed("socket") }
        defer { close(client) }
        var noSignal: Int32 = 1, limit = limit
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout.size(ofValue: limit)))
        var bytes: [UInt8] = [5, 1, 0]
        guard connect(client, address.ai_addr, address.ai_addrlen) == 0 else { return failed("connect") }
        guard send(client, bytes, 3, 0) == 3 else { return failed("send") }
        let count = recv(client, &bytes, 2, MSG_WAITALL)
        guard count >= 0 else { return failed("reply") }
        return count == 2 && bytes.starts(with: [5, 0]) ? nil : "\(host) reply: \(bytes.prefix(count))"
    }
}
