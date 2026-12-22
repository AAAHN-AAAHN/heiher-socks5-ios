import Darwin
import UIKit
import XCTest

/// What a new process of the actual app finds again, with the Server and Settings tabs alone or among others.
/// Every test ends with the same saved settings, which verify_saved_file.py then reads from the app's folder.
final class SettingsPersistenceUITests: XCTestCase {
    private let refusal = "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535."
    private let orientations = [("portrait", UIDeviceOrientation.portrait), ("landscape", .landscapeLeft)]

    @MainActor func testStartStopFieldsAndTabReturnInANewProcess() {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        for (name, orientation) in orientations {
            XCUIDevice.shared.orientation = orientation
            reveal(start, in: app)
            start.tap()
            expectServer(on: ["127.0.0.1", "::1"], in: app, "The listener serves IPv4 and IPv6")
            openSavedSettings(of: app)
            capture("settings-saved-\(name)")
            relaunch(app)
            expectServer(on: ["127.0.0.1", "::1"], in: app, "A saved Start runs again")
            open("Server", in: app)
            reveal(stop, in: app)
            XCTAssertTrue(waitUntil { !start.isEnabled && stop.isEnabled })
            stop.tap()
            XCTAssertTrue(waitUntil { start.isEnabled && !stop.isEnabled })
            XCTAssertFalse(listens("127.0.0.1") || listens("::1"))
            XCTAssertEqual(app.textFields.element(boundBy: 0).value as? String, "2")
            capture("server-restored-and-stopped-\(name)")
        }
        openSavedSettings(of: app)
        relaunch(app)
        XCTAssertFalse(waitUntil(2) { listens("127.0.0.1") }, "A saved Stop stays stopped")
        open("Server", in: app)
        XCTAssertTrue(waitUntil { start.isEnabled && !stop.isEnabled })
        openSavedSettings(of: app)
    }

    @MainActor func testARefusedStartReturnsButOnlyStartOrALaunchRepeatsIt() {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        let port = app.textFields.element(boundBy: 2)
        enter("99999", in: port, of: app)
        reveal(start, in: app)
        start.tap()
        XCTAssertTrue(app.staticTexts[refusal].waitForExistence(timeout: 5))
        openSavedSettings(of: app)
        relaunch(app)
        open("Server", in: app)
        XCTAssertTrue(app.staticTexts[refusal].waitForExistence(timeout: 5), "The saved Start is refused again")
        XCTAssertTrue(waitUntil { port.value as? String == "99999" && start.isEnabled && stop.isEnabled })
        enter("1080", in: port, of: app)
        XCTAssertFalse(waitUntil(2) { listens("127.0.0.1") }, "Correcting the port must not start the server")
        XCTAssertTrue(app.staticTexts[refusal].exists)
        openSavedSettings(of: app)
        relaunch(app)
        expectServer(in: app, "A new launch repeats the saved Start with the corrected port")
        open("Server", in: app)
        reveal(stop, in: app)
        stop.tap()
        XCTAssertTrue(waitUntil { start.isEnabled && !listens("127.0.0.1") })
        openSavedSettings(of: app)
    }

    /// A Simulator does not separate the folders of its apps, so the test can damage and repair the file.
    @MainActor func testAnUnreadableFileLocksTheInputsUntilItIsReadAgain() throws {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        let export = app.buttons["Export JSON"], retry = app.buttons["Retry Loading"]
        let workers = app.textFields.element(boundBy: 0)
        let reason = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Settings could not be loaded'")).firstMatch
        openSavedSettings(of: app)
        app.terminate()
        let folders = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: folders, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent("Library/Application Support/Socks5/settings.json") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        let file = try XCTUnwrap(files.first, "The app's folder is not beside the folder of this test")
        let saved = try Data(contentsOf: file), damaged = Data("not JSON".utf8)
        addTeardownBlock { try saved.write(to: file) }
        try damaged.write(to: file)
        app.launch()
        for (name, orientation) in orientations {
            XCUIDevice.shared.orientation = orientation
            open("Server", in: app)
            XCTAssertTrue(waitUntil(10) { reason.exists && workers.exists })
            XCTAssertFalse(workers.isEnabled || start.isEnabled || stop.isEnabled, "Defaults must not replace unread settings")
            capture("server-locked-\(name)")
            openSettings(of: app)
            XCTAssertTrue(!export.isEnabled && app.buttons["Import JSON"].isEnabled)
            for _ in 0..<4 {
                if retry.exists { break }
                app.swipeUp()
            }
            XCTAssertTrue(retry.exists && reason.exists)
            capture("settings-unreadable-\(name)")
        }
        XCTAssertEqual(try Data(contentsOf: file), damaged, "The app must not change a file that it cannot read")
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.press(.home)
        try saved.write(to: file)
        app.activate()
        open("Server", in: app)
        XCTAssertTrue(waitUntil(10) { workers.isEnabled && start.isEnabled && !reason.exists }, "Activation reads the file again")
        XCTAssertEqual(workers.value as? String, "2")
        openSavedSettings(of: app)
    }

    /// The last test by name: a new device stays busy for a while after its first dialog.
    @MainActor func testSystemFileDialogsOpenAndCloseWithoutAChange() {
        let app = launch()
        openSavedSettings(of: app)
        for title in ["Import JSON", "Export JSON", "Import JSON", "Export JSON"] {
            let button = app.buttons[title]
            XCTAssertTrue(waitUntil { button.isHittable })
            button.tap()
            if title == "Import JSON" {
                let cancel = app.buttons["Cancel"].firstMatch
                XCTAssertTrue(waitUntil(60) { cancel.exists && cancel.isHittable }, "The first dialog of a new device is slow")
                capture("dialog-import")
                cancel.tap()
                XCTAssertTrue(waitUntil { button.isHittable && !cancel.exists })
            } else {
                // The export page has no Cancel; a person drags it away.
                let save = app.buttons["DOCPicker.actionButton"]
                XCTAssertTrue(waitUntil(60) { save.exists && save.isHittable }, "The first dialog of a new device is slow")
                let name = app.textFields["DOCPicker.filenameTextField"]
                XCTAssertTrue(waitUntil { name.value as? String == "Socks5-settings" })
                capture("dialog-export")
                app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
                    .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
                    .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
                XCTAssertTrue(waitUntil { button.isHittable && !save.exists })
            }
            XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 2), "Cancelling is not an error")
        }
        relaunch(app)
        XCTAssertFalse(waitUntil(2) { listens("127.0.0.1") }, "A cancelled dialog must preserve Stop")
        openSavedSettings(of: app)
    }

    // MARK: Common states

    /// The Server tab of a stopped server with two workers on port 1080.
    @MainActor private func launch() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        addTeardownBlock { @MainActor in app.terminate(); XCUIDevice.shared.orientation = .portrait }
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        open("Server", in: app)
        XCTAssertTrue(waitUntil(10) { start.exists && (start.isEnabled || stop.isEnabled) })
        if stop.isEnabled {
            reveal(stop, in: app)
            stop.tap()
        }
        XCTAssertTrue(waitUntil { start.isEnabled && !stop.isEnabled && !listens("127.0.0.1") })
        for (index, text) in [(0, "2"), (2, "1080")] {
            let field = app.textFields.element(boundBy: index)
            if field.value as? String != text { enter(text, in: field, of: app) }
        }
        return app
    }

    /// A new process, once the old one has left the port. It opens with the Settings tab as the last one.
    @MainActor private func relaunch(_ app: XCUIApplication) {
        app.terminate()
        XCTAssertTrue(waitUntil { !listens("127.0.0.1") && !listens("::1") })
        app.launch()
        XCTAssertTrue(app.buttons["Export JSON"].waitForExistence(timeout: 10), "The last tab opens again")
    }

    /// The top of the Settings tab. Its form keeps its position, and only its visible rows exist.
    @MainActor private func openSettings(of app: XCUIApplication) {
        open("Settings", in: app)
        let export = app.buttons["Export JSON"]
        for _ in 0..<4 {
            if export.waitForExistence(timeout: 1) { return }
            app.swipeDown()
        }
        XCTAssertTrue(export.exists)
    }

    /// Only the Settings tab shows whether a change still waits for its save.
    @MainActor private func openSavedSettings(of app: XCUIApplication) {
        openSettings(of: app)
        XCTAssertTrue(waitUntil(10) {
            app.buttons["Export JSON"].isEnabled && !app.staticTexts["Saving changes..."].exists && !app.buttons["Retry Save"].exists
        }, "The settings must be saved")
    }

    // MARK: Actions and observations

    @MainActor private func open(_ name: String, in app: XCUIApplication) {
        // A server that starts disables the fields, and the keyboard goes by itself.
        if !waitUntil(2, { !app.keyboards.firstMatch.exists }) {
            // The number pad covers the tabs and has no return key; an address field closes it.
            let address = app.textFields.element(boundBy: 5)
            reveal(address, in: app)
            address.tap()
            address.typeText("\n")
            XCTAssertTrue(waitUntil { !app.keyboards.firstMatch.exists })
        }
        let tab = app.tabBars.buttons[name]
        XCTAssertTrue(waitUntil(10) { tab.exists && tab.isHittable })
        tab.tap()
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        let form = app.scrollViews.firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        for _ in 0..<12 {
            if element.isHittable { return }
            if element.frame.midY > form.frame.midY { form.swipeUp() } else { form.swipeDown() }
        }
        XCTAssertTrue(element.isHittable, "Scrolling must reach \(element)")
    }

    @MainActor private func enter(_ text: String, in field: XCUIElement, of app: XCUIApplication) {
        reveal(field, in: app)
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
