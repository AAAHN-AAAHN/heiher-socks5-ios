import UIKit
import XCTest

/// What a new process of the actual app finds again, with the Server and Settings tabs alone or among others.
/// Every test ends with the same saved settings, which verify_saved_file.py then reads from the app's folder.
final class SettingsPersistenceUITests: XCTestCase {
    private let refusal = "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535. Then press Start."
    private let orientations = [("portrait", UIDeviceOrientation.portrait), ("landscape", .landscapeLeft)]

    @MainActor func testStartStopFieldsAndTabReturnInANewProcess() {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        for (name, orientation) in orientations {
            XCUIDevice.shared.orientation = orientation
            reveal(start, in: app)
            start.tap(until: { !start.isEnabled })
            expectServer(on: ["127.0.0.1", "::1"], in: app, "The listener serves IPv4 and IPv6")
            openSavedSettings(of: app)
            capture("settings-saved-\(name)")
            relaunch(app)
            expectServer(on: ["127.0.0.1", "::1"], in: app, "A saved Start runs again")
            open("Server", in: app)
            reveal(stop, in: app)
            XCTAssertTrue(waitUntil { !start.isEnabled && stop.isEnabled })
            stop.tap(until: { start.isEnabled && !stop.isEnabled })
            XCTAssertTrue(serverRefuses() && serverRefuses("::1"))
            XCTAssertEqual(app.textFields.element(boundBy: 0).value as? String, "2")
            capture("server-restored-and-stopped-\(name)")
        }
        openSavedSettings(of: app)
        relaunch(app)
        XCTAssertFalse(waitUntil(2) { !serverRefuses() }, "A saved Stop stays stopped")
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
        start.tap(until: { app.staticTexts[refusal].exists })
        openSavedSettings(of: app)
        relaunch(app)
        open("Server", in: app)
        XCTAssertTrue(waitUntil { app.staticTexts[refusal].exists }, "The saved Start is refused again")
        XCTAssertTrue(waitUntil { port.value as? String == "99999" && start.isEnabled && stop.isEnabled })
        enter("1080", in: port, of: app)
        XCTAssertFalse(waitUntil(2) { !serverRefuses() }, "Correcting the port must not start the server")
        XCTAssertTrue(app.staticTexts[refusal].exists)
        openSavedSettings(of: app)
        relaunch(app)
        expectServer(in: app, "A new launch repeats the saved Start with the corrected port")
        open("Server", in: app)
        reveal(stop, in: app)
        stop.tap(until: { start.isEnabled && serverRefuses() })
        openSavedSettings(of: app)
    }

    /// Each failure has an alert, which opens once and closes for good.
    @MainActor func testAFailedSaveIsToldEachTimeUntilItSucceeds() throws {
        let app = launch()
        let workers = app.textFields.element(boundBy: 0)
        let retry = app.buttons["Retry Save"], alert = app.alerts.firstMatch
        openSavedSettings(of: app)
        let file = try settingsFile(), saved = try Data(contentsOf: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: file); try saved.write(to: file) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        open("Server", in: app)
        enter("3", in: workers, of: app)
        openSettings(of: app)
        swipeUp(to: retry, in: app)
        for _ in 0..<2 {
            retry.tap(until: { alert.exists })
            close(alert)
            XCTAssertFalse(waitUntil(3) { alert.exists }, "A closed alert must not return")
        }
        try FileManager.default.removeItem(at: file)
        retry.tap(until: { !retry.exists && FileManager.default.fileExists(atPath: file.path) })
        open("Server", in: app)
        XCTAssertEqual(workers.value as? String, "3")
        enter("2", in: workers, of: app)
        openSavedSettings(of: app)
    }

    @MainActor func testAnUnreadableFileLocksTheInputsUntilItIsReadAgain() throws {
        let app = launch()
        let start = app.buttons["Start"], stop = app.buttons["Stop"]
        let export = app.buttons["Export JSON"], retry = app.buttons["Retry Loading"]
        let workers = app.textFields.element(boundBy: 0)
        let reason = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Settings could not be loaded'")).firstMatch
        openSavedSettings(of: app)
        app.terminate()
        let file = try settingsFile(), saved = try Data(contentsOf: file), damaged = Data("not JSON".utf8)
        addTeardownBlock { try saved.write(to: file) }
        try damaged.write(to: file)
        app.launch()
        for (name, orientation) in orientations {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(waitUntil { reason.exists }, "The first screen tells why nothing is restored")
            capture("first-screen-unreadable-\(name)")
        }
        for (name, orientation) in orientations {
            XCUIDevice.shared.orientation = orientation
            open("Server", in: app)
            XCTAssertTrue(waitUntil { reason.exists && workers.exists })
            XCTAssertFalse(workers.isEnabled || start.isEnabled || stop.isEnabled, "Defaults must not replace unread settings")
            capture("server-locked-\(name)")
            openSettings(of: app)
            XCTAssertTrue(!export.isEnabled && app.buttons["Import JSON"].isEnabled)
            swipeUp(to: retry, in: app)
            XCTAssertTrue(reason.exists)
            capture("settings-unreadable-\(name)")
        }
        XCTAssertEqual(try Data(contentsOf: file), damaged, "The app must not change a file that it cannot read")
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.press(.home)
        // The state changes only while such a call runs the loop. Without audio the app is soon suspended.
        XCTAssertTrue(waitUntil {
            app.wait(for: .runningBackground, timeout: 1) || app.wait(for: .runningBackgroundSuspended, timeout: 1)
        })
        try saved.write(to: file)
        app.activate()
        open("Server", in: app)
        XCTAssertTrue(waitUntil { workers.isEnabled && start.isEnabled && !reason.exists }, "Activation reads the file again")
        XCTAssertEqual(workers.value as? String, "2")
        openSavedSettings(of: app)
    }

    /// The last test by name: a new device stays busy for a while after its first dialog.
    @MainActor func testSystemFileDialogsReturnAnExportedFileAndRefuseADamagedOne() throws {
        let app = launch()
        let workers = app.textFields.element(boundBy: 0), alert = app.alerts.firstMatch
        let cancel = app.buttons["Cancel"].firstMatch, save = app.buttons["DOCPicker.actionButton"]
        openSavedSettings(of: app)
        press("Import JSON", toSee: cancel, in: app)
        capture("dialog-import")
        cancel.tap(until: { !cancel.exists })
        waitUntilClosed(cancel, in: app)
        XCTAssertFalse(alert.waitForExistence(timeout: 2), "Cancelling is not an error")
        press("Export JSON", toSee: save, in: app)
        capture("dialog-export")
        // Cancel is not a button in every version of iOS, but a person can always drag the page away.
        for _ in 0..<3 where save.exists {
            app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
                .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
                .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
            _ = waitUntil(30) { !save.exists }
        }
        waitUntilClosed(save, in: app)
        XCTAssertFalse(alert.waitForExistence(timeout: 2), "Cancelling is not an error")

        press("Export JSON", toSee: save, in: app)
        XCTAssertTrue(exportedFiles().isEmpty, "No configuration should have been exported before Save")
        save.tap(until: { !save.exists })
        waitUntilClosed(save, in: app)
        XCTAssertTrue(waitUntil { exportedFiles().count == 1 }, "Save must create Socks5-settings.json without renaming it")
        let exported = try XCTUnwrap(exportedFiles().first)
        let actual = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: exported)) as? NSDictionary)
        let expected = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: settingsFile())) as? NSDictionary)
        XCTAssertEqual((actual["server"] as? NSDictionary)?["workers"] as? String, "2")
        XCTAssertEqual(actual, expected, "Export must preserve every saved setting, not just create a file")
        open("Server", in: app)
        enter("3", in: workers, of: app)
        openSavedSettings(of: app)
        importExportedFile(in: app)
        waitUntilClosed(cancel, in: app)
        open("Server", in: app)
        XCTAssertTrue(waitUntil { workers.value as? String == "2" }, "The exported value must return")

        openSavedSettings(of: app)
        relaunch(app)
        open("Server", in: app)
        XCTAssertTrue(waitUntil { workers.value as? String == "2" }, "The imported value must survive relaunch")

        // The system keeps the file in a folder that a Simulator does not hide from the test.
        let copies = exportedFiles()
        XCTAssertEqual(copies.count, 1, "On My iPhone must hold exactly one exported file")
        try Data("not JSON".utf8).write(to: XCTUnwrap(copies.first))
        openSavedSettings(of: app)
        importExportedFile(in: app)
        XCTAssertTrue(waitUntil { alert.exists }, "A refused file needs a reason")
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'The file was not imported. '")).firstMatch.exists)
        capture("dialog-refused-file")
        close(alert)
        relaunch(app)
        XCTAssertFalse(waitUntil(2) { !serverRefuses() }, "Cancelled dialogs, exports and imports must preserve Stop")
        open("Server", in: app)
        XCTAssertTrue(waitUntil { workers.value as? String == "2" }, "A refused file must change nothing")
        openSavedSettings(of: app)
    }

    /// Chooses the exported file. The dialog opens in the last folder, above it or with the recent files.
    @MainActor private func importExportedFile(in app: XCUIApplication) {
        let file = app.cells.matching(NSPredicate(format: "label BEGINSWITH 'Socks5-settings.json'")).firstMatch
        let folder = app.cells["DOC.sidebar.item.On My iPhone"]
        press("Import JSON", toSee: app.buttons["Cancel"].firstMatch, in: app)
        if !file.waitForExistence(timeout: 5) {
            app.buttons["Browse"].firstMatch.tap(until: { file.exists || folder.exists })
            if !file.exists { folder.tap(until: { file.exists }) }
        }
        XCTAssertTrue(waitUntil { file.exists && file.isHittable }, "The dialog must offer the exported file")
        file.tap(until: { !file.exists })
    }

    /// The system can hide the name field in its save dialog. The actual unrenamed exported file
    /// is the stronger observation, including on the system version without a visible field.
    private func exportedFiles() -> [URL] {
        let groups = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("../../../Shared/AppGroup").standardized
        return ((try? FileManager.default.contentsOfDirectory(at: groups, includingPropertiesForKeys: nil)) ?? [])
            .map { $0.appendingPathComponent("File Provider Storage/Socks5-settings.json") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Opens a system dialog, which stays empty for up to two minutes on a busy machine.
    @MainActor private func press(_ title: String, toSee element: XCUIElement, in app: XCUIApplication) {
        let button = app.buttons[title]
        XCTAssertTrue(waitUntil { button.isHittable && button.isEnabled })
        button.tap(until: { element.exists || !button.isHittable })
        XCTAssertTrue(waitUntil(240) { element.exists && element.isHittable }, "\(title) must open its dialog")
    }

    @MainActor private func waitUntilClosed(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(waitUntil { !element.exists && app.buttons["Export JSON"].isHittable })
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
        XCTAssertTrue(waitUntil { start.exists && (start.isEnabled || stop.isEnabled) })
        if stop.isEnabled {
            reveal(stop, in: app)
            stop.tap(until: { !stop.isEnabled })
        }
        XCTAssertTrue(waitUntil { start.isEnabled && !stop.isEnabled && serverRefuses() })
        for (index, text) in [(0, "2"), (2, "1080")] {
            let field = app.textFields.element(boundBy: index)
            if field.value as? String != text { enter(text, in: field, of: app) }
        }
        return app
    }

    /// A new process, once the old one has left the port. It opens with the Settings tab as the last one.
    @MainActor private func relaunch(_ app: XCUIApplication) {
        app.terminate()
        XCTAssertTrue(waitUntil { serverRefuses() && serverRefuses("::1") })
        app.launch()
        XCTAssertTrue(waitUntil { app.buttons["Export JSON"].exists }, "The last tab opens again")
    }

    /// The top of the Settings tab. Its form keeps its position, and only its visible rows exist.
    /// In landscape a swipe moves the form only if it is addressed to the form.
    @MainActor private func openSettings(of app: XCUIApplication) {
        open("Settings", in: app)
        let export = app.buttons["Export JSON"]
        for _ in 0..<8 {
            if export.waitForExistence(timeout: 1) { return }
            app.collectionViews.firstMatch.swipeDown(velocity: .slow)
        }
        XCTAssertTrue(export.exists)
    }

    /// Only the Settings tab shows whether a change still waits for its save.
    @MainActor private func openSavedSettings(of app: XCUIApplication) {
        openSettings(of: app)
        XCTAssertTrue(waitUntil {
            app.buttons["Export JSON"].isEnabled && !app.staticTexts["Saving changes..."].exists && !app.buttons["Retry Save"].exists
        }, "The settings must be saved")
    }

    /// A Simulator does not separate the folders of its apps, so a test can damage and repair the file.
    private func settingsFile() throws -> URL {
        let folders = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(at: folders, includingPropertiesForKeys: nil)
            .map { $0.appendingPathComponent("Library/Application Support/Socks5/settings.json") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        return try XCTUnwrap(files.first, "The app's folder is not beside the folder of this test")
    }

    // MARK: Actions and observations

    /// iOS ignores a tap on an alert that is still appearing.
    @MainActor private func close(_ alert: XCUIElement) {
        alert.buttons["OK"].tap(until: { !alert.exists })
    }

    /// The last rows of the Settings tab exist only while they are visible.
    @MainActor private func swipeUp(to button: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<8 {
            if button.exists && button.isHittable { return }
            app.collectionViews.firstMatch.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(button.exists && button.isHittable, "Scrolling must reach \(button)")
    }

    @MainActor private func open(_ name: String, in app: XCUIApplication) {
        // A server that starts disables the fields, and the keyboard goes by itself.
        if !waitUntil(2, { !app.keyboards.firstMatch.exists }) {
            // The number pad covers the tabs and has no return key; an address field closes it.
            let address = app.textFields.element(boundBy: 5)
            reveal(address, in: app)
            address.tap(until: { address.acceptsTyping })
            address.typeText("\n")
            XCTAssertTrue(waitUntil { !app.keyboards.firstMatch.exists })
        }
        let tab = app.tab(name)
        let screen = name == "Server" ? app.buttons["Start"] : app.navigationBars[name]
        XCTAssertTrue(waitUntil { tab.exists && tab.isHittable })
        tab.tap(until: { screen.exists })
    }

    @MainActor private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        let form = app.scrollViews.firstMatch
        XCTAssertTrue(waitUntil { element.exists })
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
}
