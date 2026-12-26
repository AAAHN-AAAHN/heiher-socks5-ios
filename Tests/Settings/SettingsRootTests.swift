import Foundation

/// The actual app with its root, screens and saved file, on UIHost and with the engine double.
@main @MainActor struct SettingsRootTests {
    static func main() async throws {
        try await restoredStart()
        try await fields()
        try await failedRestoredStart()
        try await editsAfterAFailedStart()
        try await importedStart()
        try await tabs()
        try await importsAndTabs()
        try await failedImports()
        try await loading()
        try await failedLoad()
        try await fileOperations()
        try await queuedPickerBeforeOff()
        try await pickerFromDiscardedWindow()
        try await failedSave()
        check(!EngineProbe.overlapped)
    }

    /// The beginning of every alert about an import.
    static let notImported = "The file was not imported. "

    static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Socks5/settings.json")
    }
    static var saved: AppSettings { get throws { try AppSettings.decoded(Data(contentsOf: file)) } }

    /// A data folder of its own for each test, because the app of the last one may still be saving.
    static func newFolder() throws {
        setenv("XDG_DATA_HOME", FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path, 1)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    /// A process that starts with this file.
    static func launch(_ data: Data) throws -> AppProcess {
        try newFolder()
        try data.write(to: file)
        AppWindow.environment.scenePhase = .inactive
        return AppProcess(Socks5App())
    }

    static func settings(port: Int, running: Bool, tab: AppSettings.Tab = .server) -> AppSettings {
        var settings = AppSettings()
        settings.server.workers = "2"
        settings.server.listenPort = String(port)
        settings.server.authUsername = "user"
        settings.server.authPassword = "secret"
        settings.background = .init(continuousLocation: true, silentAudio: true,
                                    periodicUDPEcho: .init(enabled: true, destinations: "192.0.2.1", period: "250"))
        settings.serverRunning = running
        settings.selectedTab = tab
        return settings
    }

    static func document(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try data.write(to: url)
        return url
    }

    /// The Server tab as the last one, with the saved values in its fields.
    static func form(_ window: AppWindow) async {
        await window.expect("the loaded settings") {
            window.texts.contains("Listen Port:") && window.field("Listen Port").enabled
        }
    }

    /// An alert can follow another one after a second.
    static func noAlert(_ window: AppWindow, _ requirement: String = "", line: UInt = #line) async {
        await window.settle(1200)
        check(window.alert == nil, requirement, line: line)
    }

    static func stop(_ window: AppWindow) async {
        if window.alert != nil { await window.press("OK") }
        await window.press("Server")
        if window.button("Stop").enabled { await window.press("Stop") }
        await window.expect("the stopped server") { window.texts.contains("Stopped") }
    }

    static func restoredStart() async throws {
        let starts = EngineProbe.starts
        var process = try launch(settings(port: 20001, running: true).encoded())
        var window = AppWindow(process)
        await window.expect("the restored server") { window.texts.contains("Running") }
        check(EngineProbe.starts == starts + 1 && EngineProbe.lastConfiguration.contains("port: 20001"))
        window = AppWindow(process)
        await window.settle(50)
        check(window.texts.contains("Running") && EngineProbe.starts == starts + 1, "A new window lost or repeated the server")
        check(window.field("Listen Port").text.wrappedValue == "20001" && !window.field("Listen Port").enabled)
        await window.press("Stop")
        await window.expect("the saved Stop") {
            window.texts.contains("Stopped") && (try? saved) == settings(port: 20001, running: false)
        }

        process = AppProcess(Socks5App())
        window = AppWindow(process)
        await form(window)
        await window.settle(50)
        check(EngineProbe.starts == starts + 1 && window.texts.contains("Stopped") && !window.button("Stop").enabled)
        check(window.field("Listen Port").text.wrappedValue == "20001")

        // iOS can discard the first window before the settings have been read.
        process = try launch(settings(port: 20001, running: true).encoded())
        _ = AppWindow(process)
        AppWindow.current = nil
        try await Task.sleep(for: .milliseconds(200))
        window = AppWindow(process)
        await window.expect("the server of settings that were read without a window") { window.texts.contains("Running") }
        check(EngineProbe.starts == starts + 2)
        await stop(window)
        print("PASS: a saved Start runs once per launch, also with a new window; a saved Stop stays stopped")
    }

    static func fields() async throws {
        var expected = settings(port: 20020, running: false)
        let window = AppWindow(try launch(expected.encoded()))
        await form(window)
        let texts: [(String, WritableKeyPath<ServerSettings, String>)] = [
            ("Workers", \.workers), ("Listen Address", \.listenAddress), ("Listen Port", \.listenPort),
            ("UDP Listen Address", \.udpListenAddress), ("UDP Listen Port", \.udpListenPort),
            ("Bind IPv4 Address", \.bindIPv4Address), ("Bind IPv6 Address", \.bindIPv6Address),
            ("Bind Interface", \.bindInterface), ("Auth Username", \.authUsername), ("Auth Password", \.authPassword)]
        for (number, (name, path)) in texts.enumerated() {
            window.field(name).text.wrappedValue = "value \(number)"
            expected.server[keyPath: path] = "value \(number)"
        }
        window.visit { node, _ in
            if let toggle = node.element as? ToggleElement, node.texts == ["Listen IPv6 only"] { toggle.isOn.wrappedValue = true }
        }
        expected.server.listenIPv6Only = true
        await window.expect("every option in the file") { (try? saved) == expected }
        for (number, (name, _)) in texts.enumerated() {
            check(window.field(name).text.wrappedValue == "value \(number)", "\(name) shows another option")
        }
        print("PASS: each field shows and saves its own option")
    }

    static func failedRestoredStart() async throws {
        let starts = EngineProbe.starts
        EngineProbe.failNext(-1)
        let process = try launch(settings(port: 20002, running: true).encoded())
        var window = AppWindow(process)
        let exit = "Server exited (-1). Check settings, then press Start."
        await window.expect("the failed start") { window.texts.contains(exit) }
        window = AppWindow(process)
        await window.press("Settings")
        await window.press("Server")
        await window.replace("Workers", with: "3")
        await window.settle(50)
        check(window.texts.contains(exit) && EngineProbe.starts == starts + 1, "A failed start was repeated without a request")
        await window.press("Start")
        await window.expect("the requested start") {
            EngineProbe.lastConfiguration.contains("workers: 3") && window.texts.contains("Running")
        }
        await stop(window)
        print("PASS: a restored Start that fails is not repeated by a new window, another tab or an edit")
    }

    static func editsAfterAFailedStart() async throws {
        let starts = EngineProbe.starts
        let window = AppWindow(try launch(settings(port: 20003, running: false).encoded()))
        await form(window)
        await window.replace("Listen Port", with: "99999")
        await window.press("Start")
        let refusal = "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535. Then press Start."
        await window.expect("the refusal") { window.texts.contains(refusal) && window.button("Stop").enabled }
        await window.replace("Listen Port", with: "20004")
        await window.settle(50)
        check(EngineProbe.starts == starts && window.texts.contains(refusal), "Correcting the port started the server")
        await window.press("Start")
        await window.expect("a start with the corrected port") {
            EngineProbe.starts == starts + 1 && EngineProbe.lastConfiguration.contains("port: 20004")
        }
        window.field("Bind Interface").text.wrappedValue = "en0"
        await window.expect("a restart with the last edit") {
            EngineProbe.starts == starts + 2 && EngineProbe.lastConfiguration.contains("bind-interface: 'en0'")
        }
        await stop(window)
        await window.expect("the saved edits") { (try? saved.server.bindInterface) == "en0" }
        print("PASS: with saved settings, too, only Start follows a refused start, and a running server follows its form")
    }

    static func importedStart() async throws {
        let starts = EngineProbe.starts
        let window = AppWindow(try launch(settings(port: 20005, running: false, tab: .settings).encoded()))
        await window.expect("the Settings tab") { window.texts.contains("Import JSON") }
        func choose(_ settings: AppSettings) async throws {
            await window.press("Settings")
            await window.press("Import JSON")
            await window.pick(.success(try document(settings.encoded())))
        }
        try await choose(settings(port: 20006, running: true))
        await window.expect("the imported Start") { window.texts.contains("Running") }
        check(EngineProbe.starts == starts + 1 && EngineProbe.lastConfiguration.contains("port: 20006"))
        try await choose(settings(port: 20007, running: true))
        await window.expect("the replacement") {
            EngineProbe.lastConfiguration.contains("port: 20007") && window.texts.contains("Running")
        }
        try await choose(settings(port: 20007, running: true))
        await window.settle(50)
        check(EngineProbe.starts == starts + 2, "An equal import restarted the server")
        try await choose(settings(port: 20008, running: false))
        await window.expect("the imported Stop") { window.texts.contains("Stopped") }

        EngineProbe.failNext(-1)
        await window.press("Start")
        await window.expect("a failed start") { window.texts.contains("Server exited (-1). Check settings, then press Start.") }
        try await choose(settings(port: 20008, running: true))
        await window.expect("the Start of the import") { window.texts.contains("Running") }
        check(EngineProbe.starts == starts + 4)
        await stop(window)
        print("PASS: an import starts, replaces or stops the server as its file says, also after a failed start")
    }

    static func tabs() async throws {
        let screens: [(AppSettings.Tab, name: String, text: String)] = [
            (.settings, "Settings", "Import JSON"), (.server, "Server", "Listen Port:"),
            (.statistics, "Statistics", "Total"), (.background, "Background", "Loop silent WAV")]
        for (tab, name, text) in screens {
            let window = AppWindow(try launch(settings(port: 20009, running: false, tab: tab).encoded()))
            await window.enter(.active)
            // The tab of a feature that this app does not have opens the server.
            let screen = window.texts.contains(name) ? text : "Listen Port:"
            await window.expect("the last tab") {
                window.texts.contains(screen) && !window.texts.contains("Loading saved settings...")
            }
            check(try saved.selectedTab == tab, "Opening the app changed the saved tab")
            await window.press(tab == .settings ? "Server" : "Settings")
            await window.expect("the saved tab") { (try? saved.selectedTab) == (tab == .settings ? .server : .settings) }
        }
        print("PASS: the last tab opens again; a tab that this app does not have opens the server")
    }

    /// Holds the chosen file like a provider that has to download it.
    static func whileReading(_ window: AppWindow, _ settings: AppSettings, _ action: () async throws -> Void) async throws {
        let gate = DispatchSemaphore(value: 0)
        Provider.answer = { url, _, read in gate.wait(); read(url) }
        defer { Provider.answer = { url, _, read in read(url) } }
        await window.press("Settings")
        await window.press("Import JSON")
        await window.pick(.success(try document(settings.encoded())))
        await window.expect("a sign of the import") { window.texts.contains("Importing settings...") }
        try await action()
        gate.signal()
    }

    static func importsAndTabs() async throws {
        let starts = EngineProbe.starts
        let window = AppWindow(try launch(settings(port: 20010, running: false, tab: .settings).encoded()))
        await window.expect("the Settings tab") { window.texts.contains("Import JSON") }
        try await whileReading(window, settings(port: 20011, running: true, tab: .settings)) {
            await window.press("Server")
            check(window.field("Listen Port").text.wrappedValue == "20010")
        }
        await window.expect("the import on the opened tab") { window.texts.contains("Running") }
        check(EngineProbe.starts == starts + 1 && window.field("Listen Port").text.wrappedValue == "20011")
        await noAlert(window, "A finished import shows a message")
        await window.expect("the save of both") {
            (try? saved.selectedTab) == .server && (try? saved.server.listenPort) == "20011"
        }

        try await whileReading(window, settings(port: 20012, running: true)) {
            await window.press("Server")
            await window.press("Stop")
            await window.press("Settings")
            check(window.texts.contains("Saving changes..."), "Nobody sees that Stop is not saved yet")
            await window.press("Server")
        }
        await window.expect("the reason on the opened tab") {
            window.alert == notImported + SettingsError.superseded.localizedDescription && !window.button("Start").enabled
        }
        await window.press("OK")
        check(window.texts.contains("Stopped") && window.field("Listen Port").text.wrappedValue == "20011")
        check(window.button("Start").enabled && !window.texts.contains("OK") && EngineProbe.starts == starts + 1)
        await window.press("Settings")
        check(!window.texts.contains("Importing settings..."))
        print("PASS: opening a tab leaves an import alone; Stop ends it, and the open tab says so")
    }

    /// Whatever is opened, closed or chosen while a file is read: the user learns why it was not imported.
    static func failedImports() async throws {
        let refusal = notImported + "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535."
        let invalid = settings(port: 99999, running: true), valid = settings(port: 20019, running: false, tab: .settings)
        let process = try launch(settings(port: 20018, running: false, tab: .settings).encoded())
        var window = AppWindow(process)
        await window.expect("the Settings tab") {
            window.texts.contains("Export JSON") && window.button("Export JSON").enabled
        }
        func open(_ dialog: String) async {
            await window.press(dialog)
            await window.expect("the dialog") { window.openDialog != nil }
        }
        func close() async {
            window.openDialog!.wrappedValue = false
            await window.settle()
        }
        func read(_ reason: String) async {
            await window.expect(reason) { window.alert == reason }
            await window.settle(50)
            check(window.alert == reason, "Nobody has closed the alert")
            await window.press("OK")
        }
        for dialog in ["Import JSON", "Export JSON"] {
            try await whileReading(window, valid) {
                await open(dialog)
                await close()
                await window.press("Server")
                await window.replace("Workers", with: "3")
            }
            await read(notImported + SettingsError.superseded.localizedDescription)
            check(window.field("Listen Port").text.wrappedValue == "20018")
            try await whileReading(window, invalid) { await open(dialog) }
            await noAlert(window, "The alert comes while a file dialog is open")
            check(!window.texts.contains("Importing settings..."))
            await close()
            await read(refusal)
        }

        // The window in which the file was chosen is gone, and later also the one with the alert.
        try await whileReading(window, invalid) { window = AppWindow(process) }
        await window.expect("the reason in a new window") { window.alert == refusal }
        window = AppWindow(process)
        await read(refusal)
        window = AppWindow(process)
        await noAlert(window, "A reason that was read comes again")

        // Another file, too, is chosen before the reason could be shown.
        try await whileReading(window, invalid) { await open("Import JSON") }
        await window.expect("the end of the import") { !window.texts.contains("Importing settings...") }
        await window.pick(.success(try document(valid.encoded())))
        await window.expect("the other import") { (try? saved) == valid }
        await noAlert(window, "The reason for an older file covers a newer import")

        // The failure of an export or a retry waits for its turn, or comes first.
        try await whileReading(window, invalid) { await open("Export JSON") }
        await window.expect("the end of the import") { !window.texts.contains("Importing settings...") }
        let exporter = window.exporter!
        await close()
        await window.expect("the reason after the dialog") { window.alert == refusal }
        exporter.finish(.failure(SettingsError.invalid("No space")))
        await window.settle(50)
        await read(refusal)
        await read("No space")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await window.press("Server")
        await window.replace("Workers", with: "4")
        await window.press("Settings")
        await window.expect("the failed save") { window.texts.contains("Retry Save") }
        let unsaved = window.texts.first { $0.hasPrefix("Settings could not be saved: ") }!
        try await whileReading(window, valid) { await window.press("Retry Save") }
        var reasons: [String] = []
        for _ in 0..<2 {
            await window.expect("a reason of the retry and one of the import") { window.alert != nil }
            reasons.append(window.alert!)
            await read(reasons.last!)
        }
        check(reasons.contains(notImported + "The settings destination is not a file."))
        check(reasons.contains { unsaved.hasSuffix($0) })
        await noAlert(window)
        print("PASS: no dialog, edit, new window or other failure hides why a file was not imported")
    }

    static func loading() async throws {
        let starts = EngineProbe.starts
        try newFolder()
        check(mkfifo(file.path, 0o600) == 0)
        let window = AppWindow(AppProcess(Socks5App()))
        await window.press("Server")
        await window.settle(50)
        check(window.texts.contains("Loading saved settings..."))
        for field in ["Workers", "Listen Address", "Auth Password"] {
            check(!window.field(field).enabled, "\(field) can be edited")
        }
        check(!window.button("Start").enabled && !window.button("Stop").enabled)
        await window.press("Settings")
        check(!window.button("Export JSON").enabled && window.texts.contains("Loading saved settings..."))
        let document = try settings(port: 20013, running: true, tab: .statistics).encoded(), url = file
        Task.detached { try! document.write(to: url) }
        await window.expect("the loaded settings") { window.button("Export JSON").enabled }
        await window.press("Server")
        await window.expect("the restored server") { window.texts.contains("Running") }
        check(EngineProbe.starts == starts + 1 && window.field("Listen Port").text.wrappedValue == "20013")
        await stop(window)
        print("PASS: nothing can be edited, started or exported before the saved settings are known")
    }

    static func failedLoad() async throws {
        let starts = EngineProbe.starts, broken = Data("not JSON".utf8)
        for recovery in ["activation", "button", "import"] {
            let window = AppWindow(try launch(broken))
            func notice() -> String { window.texts.first { $0.hasPrefix("Settings could not be loaded: ") } ?? "" }
            await window.press("Server")
            await window.expect("the reason") { notice().contains("The saved file is unchanged") }
            check(!window.field("Workers").enabled && !window.button("Start").enabled && !window.button("Stop").enabled)
            check(window.texts.filter { $0 == notice() }.count == 1, "The reason is shown twice")
            await window.press("Settings")
            check(!window.button("Export JSON").enabled && window.button("Import JSON").enabled && !notice().isEmpty)
            await window.press("Retry Loading")
            await window.enter(.active)
            await window.expect("another failure") {
                window.texts.contains("Retry Loading") && window.button("Retry Loading").enabled
            }
            check(try Data(contentsOf: file) == broken && EngineProbe.starts == starts)

            let valid = settings(port: 20014, running: false, tab: .settings)
            if recovery != "import" { try valid.encoded().write(to: file) }
            if recovery == "activation" { await window.enter(.background); await window.enter(.active) }
            if recovery == "button" { await window.press("Retry Loading") }
            if recovery == "import" {
                try await whileReading(window, settings(port: 99999, running: false)) {
                    check(!window.button("Retry Loading").enabled, "A retry is offered that would do nothing")
                }
                await window.expect("the refused import") { window.alert != nil }
                await window.press("OK")
                check(try Data(contentsOf: file) == broken && !notice().isEmpty && window.button("Retry Loading").enabled)
                await window.press("Import JSON")
                await window.pick(.success(try document(valid.encoded())))
            }
            await window.expect("the end of the lock after \(recovery)") {
                window.button("Export JSON").enabled && notice().isEmpty
            }
            await window.press("Server")
            check(window.field("Workers").enabled && window.field("Listen Port").text.wrappedValue == "20014")
            check(try saved.server == valid.server)
        }
        print("PASS: after a failed load every input is locked with its reason, and activation, a button or an import ends it")
    }

    static func fileOperations() async throws {
        let start = settings(port: 20015, running: false, tab: .settings)
        let other = settings(port: 20016, running: false, tab: .settings)
        let window = AppWindow(try launch(start.encoded()))
        await window.expect("the Settings tab") {
            window.texts.contains("Export JSON") && window.button("Export JSON").enabled
        }
        func export() async -> ExporterElement {
            await window.press("Export JSON")
            await window.expect("the exporter") { window.exporter != nil }
            return window.exporter!
        }
        func finish(_ exporter: ExporterElement, _ failure: String? = nil) async {
            exporter.isPresented.wrappedValue = false
            await window.settle()
            exporter.finish(failure.map { .failure(SettingsError.invalid($0)) } ?? .success(file))
            await window.settle()
        }
        func importing(_ result: Result<URL, any Error>) async { await window.press("Import JSON"); await window.pick(result) }

        check(window.texts.contains { $0.contains("password in plain text") }, "Nobody learns what an export contains")
        var exporter = await export()
        check(try AppSettings.decoded(exporter.data) == start)
        await finish(exporter)
        await noAlert(window)
        await finish(await export(), "No space")
        await window.expect("the error of the export") { window.alert == "No space" }
        await window.press("OK")
        check(window.alert == nil && window.button("Export JSON").enabled && window.button("Import JSON").enabled)
        await importing(.failure(SettingsError.invalid("No provider")))
        await window.expect("the error of the picker") { window.alert == "No provider" }
        await window.press("OK")

        // The outcome of an older export must not hide what came after it.
        exporter = await export()
        exporter.isPresented.wrappedValue = false
        await importing(.success(try document(other.encoded())))
        await window.expect("the import") { (try? saved) == other }
        exporter.finish(.failure(SettingsError.invalid("Old error")))
        await noAlert(window, "The error of an older export covers a newer import")

        // The picker can also report its result after it has closed and a newer
        // dialog has completed. Neither a stale URL nor its error may be adopted.
        let delivered = settings(port: 20020, running: false, tab: .settings)
        for (result, expected) in [(Result<URL, any Error>.success(try document(start.encoded())), delivered),
                                   (.failure(SettingsError.invalid("Old provider error")), other)] {
            await window.press("Import JSON")
            await window.expect("the older picker") { window.importer != nil }
            let older = window.importer!
            older.isPresented.wrappedValue = false
            await window.settle()
            await importing(.success(try document(expected.encoded())))
            await window.expect("the completed newer import") {
                (try? saved) == expected && !window.texts.contains("Importing settings...")
            }
            older.finish(result)
            await noAlert(window, "The outcome of an older picker covers a newer import")
            check(try saved == expected, "The URL of an older picker replaced newer settings")
        }
        exporter = await export()
        check(try AppSettings.decoded(exporter.data) == other, "A later export holds older settings")
        await finish(exporter)
        let latest = await export()
        exporter.finish(.failure(SettingsError.invalid("Old error")))
        await window.settle(50)
        check(window.exporter != nil)
        await finish(latest, "New error")
        await window.expect("the error of the last export") { window.alert == "New error" }
        await window.press("OK")
        await noAlert(window, "The error of an older export follows that of a newer one")

        // The document is prepared in the background; the picker that opens meanwhile stays alone.
        window.button("Export JSON").press()
        window.button("Import JSON").press()
        await window.settle(100)
        check(window.exporter == nil, "An older export covers the picker")
        await window.pick(.success(try document(start.encoded())))
        await window.expect("the import") { (try? saved) == start }

        // The error of a slow import after a newer one.
        let gate = DispatchSemaphore(value: 0), slow = try document(other.encoded())
        Provider.answer = { url, error, read in
            guard url == slow else { return read(url) }
            gate.wait()
            error!.pointee = NSError(domain: "Provider", code: 1)
        }
        await importing(.success(slow))
        await importing(.success(try document(other.encoded())))
        gate.signal()
        await window.expect("the newer import") { (try? saved) == other }
        await noAlert(window, "The error of an older import hides the newer one")
        Provider.answer = { url, _, read in read(url) }

        print("PASS: an export holds the saved values, and only the latest file operation reports its outcome")
    }

    static func queuedPickerBeforeOff() async throws {
        let start = settings(port: 20021, running: false, tab: .settings)
        let other = settings(port: 20022, running: true, tab: .settings)
        let process = try launch(start.encoded()), window = AppWindow(process)
        await window.expect("the settings") { window.texts.contains("Export JSON") && window.button("Export JSON").enabled }
        let store = process.storage.values.values.compactMap { $0 as? SettingsStore }.first!
        let starts = EngineProbe.starts
        await window.press("Import JSON")
        let picker = window.importer!
        picker.isPresented.wrappedValue = false
        picker.finish(.success(try document(other.encoded())))
        // The choice was made before Off, but the import task may not have started yet.
        store.set(\.serverRunning, false)
        await window.settle(500)
        check(try saved == start && !store.value.serverRunning && EngineProbe.starts == starts,
              "An accepted picker started after the newer Off and restored an older Start")
        print("PASS: a later Off supersedes an accepted picker before its deferred work starts")
    }

    static func pickerFromDiscardedWindow() async throws {
        let start = settings(port: 20023, running: false, tab: .settings)
        let other = settings(port: 20024, running: false, tab: .settings)
        let process = try launch(start.encoded()), older = AppWindow(process)
        await older.expect("the settings") { older.texts.contains("Export JSON") && older.button("Export JSON").enabled }
        await older.press("Import JSON")
        let picker = older.importer!
        picker.isPresented.wrappedValue = false
        let newer = AppWindow(process)
        await newer.press("Import JSON")
        await newer.pick(.success(try document(other.encoded())))
        await newer.expect("the newer import") { (try? saved) == other && !newer.texts.contains("Importing settings...") }
        picker.finish(.success(try document(start.encoded())))
        await newer.settle(500)
        check(try saved == other, "A picker from a discarded window replaced a newer import")
        print("PASS: a discarded window's picker cannot replace a newer file operation")
    }

    static func failedSave() async throws {
        let window = AppWindow(try launch(settings(port: 20017, running: false).encoded()))
        await form(window)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await window.press("Start")
        await window.expect("the error beside the running server") {
            window.texts.contains("Running") && window.texts.contains { $0.hasPrefix("Settings could not be saved: ") }
        }
        await window.press("Stop")
        await window.expect("Stop without a save") { window.texts.contains("Stopped") }
        await window.press("Settings")
        await window.press("Retry Save")
        await window.expect("the outcome of the retry") { window.alert != nil }
        await window.press("OK")
        try FileManager.default.removeItem(at: file)
        await window.press("Retry Save")
        await window.expect("the save") { !window.texts.contains("Storage error") && (try? saved.server.listenPort) == "20017" }
        await noAlert(window)
        check(try !saved.serverRunning)
        print("PASS: a failed save stops neither Start nor Stop, is shown on both tabs and can be retried")
    }
}
