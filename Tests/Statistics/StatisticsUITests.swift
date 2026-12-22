import Darwin
import UIKit
import XCTest

/// The Statistics screen of the actual app, alone or among its other tabs, while this test exchanges
/// known bytes with its server.
final class StatisticsUITests: XCTestCase {
    /// The bytes of the current server run by peer address, as the sockets of this test saw them.
    private var expected: [String: (received: Int, sent: Int)] = [:]

    @MainActor func testTablesInBothOrientations() throws {
        let app = launch()
        startServer(in: app)
        try relay(from: "127.0.0.1")
        try relay(from: "::1")
        stopServer(in: app)
        show("Statistics", in: app)
        for (name, orientation) in [("portrait", UIDeviceOrientation.portrait), ("landscape", .landscapeLeft)] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertEqual(titles(in: app), ["Total", "127.0.0.1", "::1"])
            checkTable("Total", in: app)
            capture("statistics-\(name)")
            checkTable("127.0.0.1", in: app)
            checkTable("::1", in: app)
            capture("statistics-last-table-\(name)")
        }
    }

    @MainActor func testEveryVisitKeepsTheLastValues() throws {
        let app = launch()
        startServer(in: app)
        try relay(from: "127.0.0.1", sizes: [2048])
        show("Statistics", in: app)
        checkTable("127.0.0.1", in: app)
        // The server counts while another tab is selected.
        show("Server", in: app)
        try relay(from: "::1", sizes: [2048])
        show("Statistics", in: app)
        XCTAssertFalse(text("No peer socket I/O recorded yet.", in: app).exists)
        for title in ["Total", "127.0.0.1", "::1"] { checkTable(title, in: app) }

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(waitUntil(10) { app.state != .runningForeground })
        app.activate()
        XCTAssertTrue(app.navigationBars["Statistics"].waitForExistence(timeout: 10))
        XCTAssertFalse(text("No peer socket I/O recorded yet.", in: app).exists)
        for title in ["Total", "127.0.0.1", "::1"] { checkTable(title, in: app) }
        capture("statistics-after-return")
        stopServer(in: app)
    }

    @MainActor func testEveryServerRunStartsAtZero() throws {
        let app = launch()
        startServer(in: app)
        checkNoTraffic(in: app)
        capture("statistics-without-traffic")
        try relay(from: "127.0.0.1", sizes: [64])
        try relay(from: "::1", sizes: [64])
        checkTable("Total", in: app)
        XCTAssertEqual(titles(in: app), ["Total", "127.0.0.1", "::1"])
        stopServer(in: app)
        show("Statistics", in: app)
        checkTable("Total", in: app)

        startServer(in: app)
        checkNoTraffic(in: app)
        try relay(from: "::1", sizes: [64])
        try relay(from: "127.0.0.1", sizes: [64])
        checkTable("Total", in: app)
        XCTAssertEqual(titles(in: app), ["Total", "::1", "127.0.0.1"], "The order of the new run")
        stopServer(in: app)
        app.terminate()
        app.launch()
        expected = [:]
        checkNoTraffic(in: app)
    }

    @MainActor func testExplanationsOfTheValues() {
        let app = launch()
        show("Statistics", in: app)
        let lines = ["In + Out: the sum of both directions before display rounding.", "Values use two decimal places."]
        for line in lines {
            reveal([text(line, in: app)], in: app)
            XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", line)).count, 1)
        }
        capture("statistics-explanations")
    }

    // MARK: The app

    /// The app with a stopped server.
    @MainActor private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
        }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        show("Server", in: app)
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        // An app that saves its settings enables neither button before it has read them.
        XCTAssertTrue(waitUntil(10) { start.exists && (start.isEnabled || stop.isEnabled) })
        if stop.isEnabled { stopServer(in: app) }
        return app
    }

    @MainActor private func startServer(in app: XCUIApplication) {
        show("Server", in: app)
        press(app.buttons["Start"], in: app)
        XCTAssertTrue(waitUntil { app.buttons["Stop"].isEnabled && !app.buttons["Start"].isEnabled })
        expected = [:]
    }

    @MainActor private func stopServer(in app: XCUIApplication) {
        show("Server", in: app)
        press(app.buttons["Stop"], in: app)
        XCTAssertTrue(waitUntil { app.buttons["Start"].isEnabled && !app.buttons["Stop"].isEnabled })
    }

    @MainActor private func press(_ button: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        for _ in 0..<6 where !button.isHittable { app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(button.isHittable && button.isEnabled)
        button.tap()
    }

    @MainActor private func show(_ name: String, in app: XCUIApplication) {
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.tap()
    }

    @MainActor private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func waitUntil(_ seconds: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < end
        return false
    }

    // MARK: The Statistics screen

    @MainActor private func text(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    @MainActor private func isVisible(_ element: XCUIElement) -> Bool { element.exists && element.isHittable }

    @MainActor private func scrollToTop(in app: XCUIApplication) {
        let title = app.staticTexts["total-title"]
        XCTAssertTrue(app.collectionViews.firstMatch.waitForExistence(timeout: 5))
        for _ in 0..<12 where !isVisible(title) { app.collectionViews.firstMatch.swipeDown() }
        XCTAssertTrue(isVisible(title))
    }

    @MainActor private func scrollDown(in app: XCUIApplication) {
        let form = app.collectionViews.firstMatch
        let from = form.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.65))
        let to = form.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.40))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    /// Scrolls in small steps until all elements are visible together.
    @MainActor private func reveal(_ elements: [XCUIElement], in app: XCUIApplication) {
        func allVisible() -> Bool { elements.allSatisfy { isVisible($0) } }
        if allVisible() { return }
        scrollToTop(in: app)
        for _ in 0..<20 where !allVisible() { scrollDown(in: app) }
        XCTAssertTrue(allVisible(), "Scrolling must reach \(elements)")
    }

    /// The titles of all tables from top to bottom. The explanations follow the last table.
    @MainActor private func titles(in app: XCUIApplication) -> [String] {
        let headers = app.staticTexts.matching(NSPredicate(format: "identifier MATCHES 'total-title|client-[0-9]+'"))
        var found: [String] = []
        scrollToTop(in: app)
        for _ in 0..<20 {
            let shown = headers.allElementsBoundByIndex.sorted { $0.frame.minY < $1.frame.minY }.map { $0.label }
            found += shown.filter { !found.contains($0) }
            if isVisible(app.staticTexts["measurement-speed"]) { break }
            scrollDown(in: app)
        }
        return found
    }

    /// Labels, places and values of one table when no byte moves any more.
    @MainActor private func checkTable(_ title: String, in app: XCUIApplication) {
        var traffic = expected[title] ?? (0, 0)
        if title == "Total" {
            traffic = expected.values.reduce((0, 0)) { ($0.0 + $1.received, $0.1 + $1.sent) }
        }
        let header = text(title, in: app)
        reveal([header], in: app)
        let id = title == "Total" ? "total" : header.identifier
        func cell(_ name: String) -> XCUIElement { app.staticTexts[id + "-" + name] }
        reveal([cell("column-in"), cell("usage-sum")], in: app)
        let sum = cell("usage-sum"), rate = cell("speed-sum")
        XCTAssertTrue(waitUntil {
            sum.label == kilobytes(traffic.received + traffic.sent) && rate.label == "0.00 Kbps"
        }, "\(title): \(sum.label), \(rate.label), expected \(traffic)")

        let speed = cell("label-speed"), volume = cell("label-volume")
        XCTAssertEqual([speed.label, volume.label], ["Spd.", "Vol."])
        XCTAssertEqual(speed.frame.minX, volume.frame.minX, accuracy: 1)
        XCTAssertEqual(speed.frame.maxX, volume.frame.maxX, accuracy: 1)
        XCTAssertLessThan(speed.frame.width, cell("column-out").frame.midX - cell("column-in").frame.midX,
                          "The labels leave more room for the values")
        var left = speed.frame.maxX
        for (column, name, bytes) in [("in", "In", traffic.received), ("out", "Out", traffic.sent),
                                      ("sum", "In + Out", traffic.received + traffic.sent)] {
            let heading = cell("column-" + column), rate = cell("speed-" + column), amount = cell("usage-" + column)
            XCTAssertTrue(isVisible(heading) && isVisible(rate) && isVisible(amount))
            XCTAssertEqual([heading.label, rate.label, amount.label], [name, "0.00 Kbps", kilobytes(bytes)])
            XCTAssertEqual(heading.frame.midX, rate.frame.midX, accuracy: 1)
            XCTAssertEqual(heading.frame.midX, amount.frame.midX, accuracy: 1)
            XCTAssertLessThan(heading.frame.minY, rate.frame.minY)
            XCTAssertLessThan(rate.frame.minY, amount.frame.minY)
            XCTAssertEqual(speed.frame.midY, rate.frame.midY, accuracy: 1)
            XCTAssertEqual(volume.frame.midY, amount.frame.midY, accuracy: 1)
            XCTAssertLessThanOrEqual(left, min(rate.frame.minX, amount.frame.minX) + 1, "Columns must not overlap")
            left = max(rate.frame.maxX, amount.frame.maxX)
        }
    }

    @MainActor private func checkNoTraffic(in app: XCUIApplication) {
        show("Statistics", in: app)
        checkTable("Total", in: app)
        XCTAssertEqual(titles(in: app), ["Total"])
        reveal([text("No peer socket I/O recorded yet.", in: app)], in: app)
    }

    private func kilobytes(_ bytes: Int) -> String {
        var exact = Decimal(bytes) / 1_000
        var rounded = Decimal()
        NSDecimalRound(&rounded, &exact, 2, .plain)
        return String(format: "%.2f KB", locale: Locale(identifier: "en_US_POSIX"),
                      NSDecimalNumber(decimal: rounded).doubleValue)
    }

    // MARK: Traffic

    /// Sends datagrams of these sizes through the server to a service on 127.0.0.1, which returns them.
    private func relay(from client: String, sizes: [Int] = [64, 2048, 48001]) throws {
        let datagrams = open(SOCK_DGRAM, client), service = open(SOCK_DGRAM, "127.0.0.1")
        var control: Int32 = -1
        defer { [control, datagrams, service].forEach { close($0) } }
        XCTAssertTrue(waitUntil {
            control = open(SOCK_STREAM, client)
            if withAddress(client, 1080, { connect(control, $0, $1) }) { return true }
            close(control)
            return false
        }, "The server must listen")
        XCTAssertTrue(withAddress(client, 0) { bind(datagrams, $0, $1) })
        XCTAssertTrue(withAddress("127.0.0.1", 0) { bind(service, $0, $1) })

        transmit([5, 1, 0], control)
        XCTAssertEqual(receive(2, control), [5, 0])
        let address: [UInt8] = client == "::1" ? [4] + Array(repeating: 0, count: 15) + [1] : [1, 127, 0, 0, 1]
        let request = [5, 3, 0] + address + port(datagrams)
        transmit(request, control)
        let head = receive(4, control)
        XCTAssertEqual(Array(head.prefix(3)), [5, 0, 0])
        let bound = receive(head.last == 1 ? 6 : 18, control).suffix(2).map(Int.init)
        let relayPort = try XCTUnwrap(bound.first) * 256 + XCTUnwrap(bound.last)
        XCTAssertTrue(withAddress(client, relayPort) { connect(datagrams, $0, $1) })
        count(client, received: 2 + (head.last == 1 ? 10 : 22), sent: 3 + request.count)

        for size in sizes {
            let payload = (0..<size).map { UInt8($0 % 251) }
            let packet = [0, 0, 0, 1, 127, 0, 0, 1] + port(service) + payload
            transmit(packet, datagrams)
            var peer = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            var data = [UInt8](repeating: 0, count: 65536)
            let returned = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(service, &data, data.count, 0, $0, &length) == size
                        && sendto(service, data, size, 0, $0, length) == size
                }
            }
            XCTAssertTrue(returned && Array(data.prefix(size)) == payload, "\(size) bytes at the service")
            let answer = receive(65536, datagrams)
            XCTAssertTrue(answer.count > 3 && answer.count == size + (answer[3] == 1 ? 10 : 22)
                          && Array(answer.suffix(size)) == payload, "\(size) bytes at the client")
            count(client, received: answer.count, sent: packet.count)
            count("127.0.0.1", received: size, sent: size)
        }
    }

    private func count(_ peer: String, received: Int, sent: Int) {
        expected[peer, default: (0, 0)].received += received
        expected[peer, default: (0, 0)].sent += sent
    }

    /// A socket for datagrams of any size, with a limit of two seconds for each call.
    private func open(_ type: Int32, _ host: String) -> Int32 {
        let descriptor = socket(host.contains(":") ? AF_INET6 : AF_INET, type, 0)
        var noSignal: Int32 = 1
        var size: Int32 = 256 * 1024
        var limit = timeval(tv_sec: 2, tv_usec: 0)
        XCTAssertEqual(setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, 4), 0)
        for option in [SO_SNDBUF, SO_RCVBUF] {
            XCTAssertEqual(setsockopt(descriptor, SOL_SOCKET, option, &size, 4), 0)
        }
        for option in [SO_SNDTIMEO, SO_RCVTIMEO] {
            XCTAssertEqual(setsockopt(descriptor, SOL_SOCKET, option, &limit, socklen_t(MemoryLayout<timeval>.size)), 0)
        }
        return descriptor
    }

    private func withAddress(_ host: String, _ port: Int, _ use: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Bool {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_socktype = SOCK_STREAM
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &found) == 0, let entry = found?.pointee else { return false }
        defer { freeaddrinfo(found) }
        return use(entry.ai_addr, entry.ai_addrlen) == 0
    }

    /// The port of a bound socket in network byte order.
    private func port(_ descriptor: Int32) -> [UInt8] {
        var address = sockaddr_in6()
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(getsockname(descriptor, $0, &length), 0)
            }
        }
        return [UInt8(UInt16(bigEndian: address.sin6_port) >> 8), UInt8(UInt16(bigEndian: address.sin6_port) & 255)]
    }

    private func transmit(_ bytes: [UInt8], _ descriptor: Int32) {
        XCTAssertEqual(send(descriptor, bytes, bytes.count, 0), bytes.count)
    }

    /// All bytes of a reply, or one datagram.
    private func receive(_ count: Int, _ descriptor: Int32) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        let size = recv(descriptor, &bytes, count, MSG_WAITALL)
        XCTAssertGreaterThan(size, 0)
        return Array(bytes.prefix(max(size, 0)))
    }
}
