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
            let form = app.collectionViews.firstMatch
            XCTAssertTrue(waitUntil {
                form.exists && (form.frame.width > form.frame.height) == (orientation == .landscapeLeft)
            })
            checkTable("Total", in: app)
            capture("statistics-\(name)")
            checkTitles(["Total", "127.0.0.1", "::1"], in: app)
            checkTable("127.0.0.1", in: app)
            checkTable("::1", in: app)
            capture("statistics-last-table-\(name)")
        }
    }

    @MainActor func testSpeedsOfOneDirection() throws {
        let app = launch()
        startServer(in: app)
        let (control, datagrams, service) = try associate(from: "::1")
        defer { [control, datagrams, service].forEach { close($0) } }
        // The service never answers.
        let timer = stream(datagram(Array(repeating: 0, count: 1000), for: service), from: datagrams)
        defer { timer.cancel() }
        show("Statistics", in: app)
        checkSpeeds("::1", moving: "out", still: "in", in: app)
        checkSpeeds("127.0.0.1", moving: "in", still: "out", in: app)
        capture("statistics-speeds")
        stopServer(in: app)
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
        // The state changes only while such a call runs the loop. Without audio the app is soon suspended.
        XCTAssertTrue(waitUntil {
            app.wait(for: .runningBackground, timeout: 1) || app.wait(for: .runningBackgroundSuspended, timeout: 1)
        })
        app.activate()
        XCTAssertTrue(waitUntil { app.navigationBars["Statistics"].exists })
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
        checkTitles(["Total", "127.0.0.1", "::1"], in: app)
        stopServer(in: app)
        show("Statistics", in: app)
        checkTable("Total", in: app)

        startServer(in: app)
        checkNoTraffic(in: app)
        try relay(from: "::1", sizes: [64])
        try relay(from: "127.0.0.1", sizes: [64])
        checkTable("Total", in: app)
        // The order of the new run.
        checkTitles(["Total", "::1", "127.0.0.1"], in: app)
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
            XCTAssertEqual(texts(in: app).filter { $0.label == line }.count, 1)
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
        XCTAssertTrue(waitUntil { start.isEnabled || stop.isEnabled })
        if stop.isEnabled { stopServer(in: app) }
        return app
    }

    @MainActor private func startServer(in app: XCUIApplication) {
        show("Server", in: app)
        press("Start", in: app) { app.buttons["Stop"].isEnabled && !app.buttons["Start"].isEnabled }
        expected = [:]
    }

    @MainActor private func stopServer(in app: XCUIApplication) {
        show("Server", in: app)
        press("Stop", in: app) { app.buttons["Start"].isEnabled && !app.buttons["Stop"].isEnabled }
    }

    @MainActor private func press(_ name: String, in app: XCUIApplication, until done: () -> Bool) {
        let button = app.buttons[name]
        XCTAssertTrue(waitUntil {
            if button.isHittable { return button.isEnabled }
            scroll(in: app) { app.scrollViews.firstMatch.swipeUp() }
            return false
        })
        button.tap(until: done)
    }

    /// Selects a tab and waits for its screen, because a tap returns before the app has handled it.
    @MainActor private func show(_ name: String, in app: XCUIApplication) {
        let tab = app.tab(name)
        let screen = name == "Server" ? app.buttons["Start"] : app.navigationBars[name]
        XCTAssertTrue(waitUntil { tab.exists })
        tab.tap(until: { tab.isSelected && screen.exists })
    }

    // MARK: The Statistics screen

    @MainActor private func text(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// All texts of the screen at one moment. Every property of an element is a query of its own.
    @MainActor private func texts(in app: XCUIApplication) -> [XCUIElementSnapshot] {
        func texts(of element: XCUIElementSnapshot) -> [XCUIElementSnapshot] {
            element.elementType == .staticText ? [element] : element.children.flatMap { texts(of: $0) }
        }
        return (try? app.snapshot()).map { texts(of: $0) } ?? []
    }

    /// Waits until the texts have moved, because a gesture returns before the app has handled it. At the
    /// end of the list nothing moves.
    @MainActor private func scroll(in app: XCUIApplication, _ gesture: () -> Void) {
        let places = { self.texts(in: app).map { $0.frame.minY } }
        let before = places()
        gesture()
        let end = Date().addingTimeInterval(5)
        while places() == before && Date() < end { Thread.sleep(forTimeInterval: 0.05) }
    }

    @MainActor private func scrollToTop(in app: XCUIApplication) {
        let form = app.collectionViews.firstMatch, title = app.staticTexts["total-title"]
        XCTAssertTrue(waitUntil {
            if title.exists && title.isHittable { return true }
            if form.exists { scroll(in: app) { form.swipeDown() } }
            return false
        })
    }

    @MainActor private func scrollDown(in app: XCUIApplication) {
        let form = app.collectionViews.firstMatch
        let from = form.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.65))
        let to = form.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.40))
        scroll(in: app) {
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
    }

    /// Scrolls in small steps until all elements are visible together. Every twentieth step starts again
    /// at the top, in case the app has handled one too late.
    @MainActor private func reveal(_ elements: [XCUIElement], in app: XCUIApplication) {
        for step in 0..<60 {
            if elements.allSatisfy({ $0.exists && $0.isHittable }) { return }
            if step % 20 == 0 { scrollToTop(in: app) } else { scrollDown(in: app) }
        }
        XCTFail("Scrolling must reach \(elements)")
    }

    /// The titles of all tables from top to bottom. The explanations follow the last table.
    @MainActor private func checkTitles(_ titles: [String], in app: XCUIApplication) {
        var found: [String] = []
        XCTAssertTrue(waitUntil {
            found = []
            scrollToTop(in: app)
            for _ in 0..<20 {
                let shown = texts(in: app).sorted { $0.frame.minY < $1.frame.minY }
                for text in shown where !found.contains(text.label) {
                    let title = text.identifier.range(of: "^(total-title|address-[0-9]+)$", options: .regularExpression)
                    if title != nil { found.append(text.label) }
                }
                if shown.contains(where: { $0.identifier == "measurement-speed" }) { break }
                scrollDown(in: app)
            }
            return found == titles
        }, "The tables are \(found), not \(titles)")
    }

    /// Labels, places and values of one table when no byte moves any more.
    @MainActor private func checkTable(_ title: String, in app: XCUIApplication) {
        var traffic = expected[title] ?? (0, 0)
        if title == "Total" {
            traffic = expected.values.reduce((0, 0)) { ($0.0 + $1.received, $0.1 + $1.sent) }
        }
        let labels: KeyValuePairs = [
            "column-in": "In", "column-out": "Out", "column-sum": "In + Out",
            "label-speed": "Spd.", "speed-in": "0.00 Kbps", "speed-out": "0.00 Kbps", "speed-sum": "0.00 Kbps",
            "label-volume": "Vol.", "usage-in": kilobytes(traffic.received), "usage-out": kilobytes(traffic.sent),
            "usage-sum": kilobytes(traffic.received + traffic.sent),
        ]
        let header = text(title, in: app)
        reveal([header], in: app)
        let id = title == "Total" ? "total" : header.identifier
        reveal(labels.map { app.staticTexts[id + "-" + $0.key] }, in: app)
        var cells: [String: XCUIElementSnapshot] = [:]
        XCTAssertTrue(waitUntil {
            cells = [:]
            for text in texts(in: app) where text.identifier.hasPrefix(id + "-") {
                cells[String(text.identifier.dropFirst(id.count + 1))] = text
            }
            return labels.allSatisfy { cells[$0.key]?.label == $0.value }
        }, "\(title) shows \(cells.mapValues { $0.label }), not \(labels)")

        func frame(_ name: String) -> CGRect { cells[name]!.frame }
        let speed = frame("label-speed"), volume = frame("label-volume")
        XCTAssertEqual(speed.minX, volume.minX, accuracy: 1)
        XCTAssertEqual(speed.maxX, volume.maxX, accuracy: 1)
        XCTAssertLessThan(speed.width, frame("column-out").midX - frame("column-in").midX,
                          "The labels leave more room for the values")
        var left = speed.maxX
        for column in ["in", "out", "sum"] {
            let heading = frame("column-" + column), rate = frame("speed-" + column), amount = frame("usage-" + column)
            XCTAssertEqual(heading.midX, rate.midX, accuracy: 1)
            XCTAssertEqual(heading.midX, amount.midX, accuracy: 1)
            XCTAssertLessThan(heading.minY, rate.minY)
            XCTAssertLessThan(rate.minY, amount.minY)
            XCTAssertEqual(speed.midY, rate.midY, accuracy: 1)
            XCTAssertEqual(volume.midY, amount.midY, accuracy: 1)
            XCTAssertLessThanOrEqual(left, min(rate.minX, amount.minX) + 1, "Columns must not overlap")
            left = max(rate.maxX, amount.maxX)
        }
    }

    /// The speeds of one table while bytes move in one direction only.
    @MainActor private func checkSpeeds(_ title: String, moving: String, still: String, in app: XCUIApplication) {
        let header = text(title, in: app)
        reveal([header], in: app)
        let names = [moving, still, "sum"].map { header.identifier + "-speed-" + $0 }
        reveal(names.map { app.staticTexts[$0] }, in: app)
        var speeds: [String] = []
        XCTAssertTrue(waitUntil {
            let shown = texts(in: app)
            speeds = names.compactMap { name in shown.first { $0.identifier == name }?.label }
            return speeds.count == 3 && speeds[0] != "0.00 Kbps" && speeds[1] == "0.00 Kbps" && speeds[2] == speeds[0]
        }, "\(title) shows \(speeds) for \(moving), \(still) and both")
    }

    @MainActor private func checkNoTraffic(in app: XCUIApplication) {
        show("Statistics", in: app)
        checkTable("Total", in: app)
        checkTitles(["Total"], in: app)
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

    /// Opens a UDP association of a client and a service on 127.0.0.1. The caller closes the sockets.
    private func associate(from client: String) throws -> (control: Int32, datagrams: Int32, service: Int32) {
        let datagrams = open(SOCK_DGRAM, client), service = open(SOCK_DGRAM, "127.0.0.1")
        var control: Int32 = -1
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
        return (control, datagrams, service)
    }

    /// Sends datagrams of these sizes through the server to the service, which returns half of each, so that
    /// In and Out of a table differ.
    private func relay(from client: String, sizes: [Int] = [64, 2048, 48001]) throws {
        let (control, datagrams, service) = try associate(from: client)
        defer { [control, datagrams, service].forEach { close($0) } }
        for size in sizes {
            let payload = (0..<size).map { UInt8($0 % 251) }, reply = payload.prefix(size / 2)
            let packet = datagram(payload, for: service)
            transmit(packet, datagrams)
            var peer = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            var data = [UInt8](repeating: 0, count: 65536)
            let returned = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(service, &data, data.count, 0, $0, &length) == size
                        && sendto(service, data, reply.count, 0, $0, length) == reply.count
                }
            }
            XCTAssertTrue(returned && Array(data.prefix(size)) == payload, "\(size) bytes at the service")
            let answer = receive(65536, datagrams)
            XCTAssertTrue(answer.count > 3 && answer.count == reply.count + (answer[3] == 1 ? 10 : 22)
                          && answer.suffix(reply.count) == reply, "\(reply.count) bytes at the client")
            count(client, received: answer.count, sent: packet.count)
            count("127.0.0.1", received: size, sent: reply.count)
        }
    }

    /// Sends a datagram twenty times a second until the timer is cancelled.
    private func stream(_ packet: [UInt8], from datagrams: Int32) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource()
        timer.setEventHandler { send(datagrams, packet, packet.count, 0) }
        timer.schedule(deadline: .now(), repeating: 0.05)
        timer.resume()
        return timer
    }

    private func datagram(_ payload: [UInt8], for service: Int32) -> [UInt8] {
        [0, 0, 0, 1, 127, 0, 0, 1] + port(service) + payload
    }

    private func count(_ peer: String, received: Int, sent: Int) {
        expected[peer, default: (0, 0)].received += received
        expected[peer, default: (0, 0)].sent += sent
    }

    /// A socket for datagrams of any size. Only a server that never answers reaches the limit of a call.
    private func open(_ type: Int32, _ host: String) -> Int32 {
        let descriptor = socket(host.contains(":") ? AF_INET6 : AF_INET, type, 0)
        var noSignal: Int32 = 1
        var size: Int32 = 256 * 1024
        var limit = timeval(tv_sec: 60, tv_usec: 0)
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
