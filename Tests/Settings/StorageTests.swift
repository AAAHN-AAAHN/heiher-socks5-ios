import Foundation
#if canImport(Combine)
import Combine
#endif

/// The store with real files. Disk only decides when an operation runs and whether it fails.
@main @MainActor struct StorageTests {
    static func main() async throws {
        try await firstLaunch()
        try await everyEdit()
        try await equalChoices()
        try await editsDuringASave()
        try await failedSave()
        try await imports()
        try await newerChoices()
        try await tabs()
        try await severalImports()
        try await beforeLoading()
        try await failedLoad()
        try await leftoverCopy()
        try await observers()
        try await startAndStop()
        try await failedRollback()
        try await coordination()
        try await sequence()
    }

    /// Values that differ from the defaults in every field.
    static func example(_ index: Int = 0) -> AppSettings {
        var settings = AppSettings()
        settings.server.workers = "2"
        settings.server.listenAddress = "0.0.0.0"
        settings.server.listenPort = String(19081 + index)
        settings.server.udpListenAddress = "127.0.0.1"
        settings.server.udpListenPort = "0"
        settings.server.bindIPv4Address = "127.0.0.2"
        settings.server.bindIPv6Address = "::1"
        settings.server.bindInterface = "en0"
        settings.server.authUsername = "user"
        settings.server.authPassword = "secret'\(index)"
        settings.server.listenIPv6Only = true
        settings.serverRunning = true
        settings.background = .init(continuousLocation: true, silentAudio: true, periodicUDPEcho:
            .init(enabled: true, destinations: "192.0.2.\(index)", period: "250"))
        settings.selectedTab = .background
        return settings
    }

    static func firstLaunch() async throws {
        let first = try Fixture()
        try FileManager.default.removeItem(at: first.file.deletingLastPathComponent())
        let fresh = await first.loaded()
        check(fresh.loadState == .ready && fresh.value == AppSettings() && fresh.errorMessage == nil)
        try await fresh.flush()
        check(try first.saved == AppSettings())
        try first.end()

        let keys = ["background.silentAudio", "background.continuousLocation"]
        let fixture = try Fixture()
        for key in keys { fixture.defaults.set(true, forKey: key) }
        fixture.disk.fail(.write)
        let store = await fixture.loaded()
        _ = await failure { try await store.flush() }
        check(store.value.background.silentAudio && store.value.background.continuousLocation && store.errorMessage != nil)
        check(keys.allSatisfy { fixture.defaults.bool(forKey: $0) }, "A failed save discarded the former switches")
        fixture.disk.fail(.write, false)
        store.set(\.background.silentAudio, true)
        try await store.flush()
        check(keys.allSatisfy { fixture.defaults.object(forKey: $0) == nil } && store.errorMessage == nil)
        check(try fixture.saved == store.value && store.value.background.silentAudio)
        try fixture.end()
        print("PASS: a missing file means defaults or the former switches, which are removed after the first save")
    }

    static func everyEdit() async throws {
        let fixture = try Fixture()
        var store = await fixture.loaded()
        let texts: [(WritableKeyPath<AppSettings, String>, String)] = [
            (\.server.workers, "8"), (\.server.listenAddress, "127.0.0.1"), (\.server.listenPort, ""),
            (\.server.udpListenAddress, "::1"), (\.server.udpListenPort, "0"), (\.server.bindIPv4Address, "127.0.0.2"),
            (\.server.bindIPv6Address, "::1"), (\.server.bindInterface, "en0"), (\.server.authUsername, "user's"),
            (\.server.authPassword, "\u{e9}"), (\.server.authPassword, "e\u{301}"),
            (\.background.periodicUDPEcho.destinations, "\u{ac00}"),
            (\.background.periodicUDPEcho.destinations, "\u{1100}\u{1161}"), (\.background.periodicUDPEcho.period, "")]
        for (path, text) in texts {
            store.binding(path).wrappedValue = text
            check(store.value[keyPath: path].utf8.elementsEqual(text.utf8), "An edit waits for its save")
            try await store.flush()
            store = await fixture.loaded()
            check(store.value[keyPath: path].utf8.elementsEqual(text.utf8), "An edit was not restored exactly")
        }
        for path in [\AppSettings.serverRunning, \.server.listenIPv6Only, \.background.continuousLocation,
                     \.background.silentAudio, \.background.periodicUDPEcho.enabled] {
            for choice in [true, false] {
                store.set(path, choice)
                try await store.flush()
                store = await fixture.loaded()
                check(store.value[keyPath: path] == choice)
            }
        }
        for tab in [AppSettings.Tab.server, .background, .settings, .statistics] {
            store.set(\.selectedTab, tab)
            try await store.flush()
            store = await fixture.loaded()
            check(store.value.selectedTab == tab)
        }
        try fixture.end()
        print("PASS: every edit is live at once, saved by itself and restored byte for byte, also an unfinished one")
    }

    static func equalChoices() async throws {
        let fixture = try Fixture(example()), store = await fixture.loaded()
        let past = [FileAttributeKey.modificationDate: Date(timeIntervalSince1970: 1)]
        try FileManager.default.setAttributes(past, ofItemAtPath: fixture.file.path)
        func identity() throws -> [NSObject?] {
            let attributes = try FileManager.default.attributesOfItem(atPath: fixture.file.path)
            return [attributes[.modificationDate] as? NSObject, attributes[.systemFileNumber] as? NSObject]
        }
        let before = try identity(), revision = store.change.revision
        for _ in 0..<10_000 {
            store.set(\.serverRunning, true)
            store.binding(\.server.authPassword).wrappedValue = store.value.server.authPassword
        }
        try await store.flush()
        check(try identity() == before && fixture.disk.count(.write) == 0, "An unchanged value was written")
        check(store.change.revision == revision + 20_000, "An equal explicit choice was not counted")
        try fixture.end()
        print("PASS: choosing the same value again is a choice, but writes nothing")
    }

    static func editsDuringASave() async throws {
        let fixture = try Fixture(example()), store = await fixture.loaded(), disk = fixture.disk
        // A file that is replaced and not rewritten stays complete in whatever still refers to it.
        let replaced = fixture.folder.appendingPathComponent("replaced"), before = try fixture.bytes
        try FileManager.default.linkItem(at: fixture.file, to: replaced)
        disk.hold(.write)
        store.set(\.background.silentAudio, false)
        await disk.reached()
        for _ in 0..<10_000 { store.set(\.background.silentAudio, false) }
        check(store.savePending, "An equal choice hides the running save")
        disk.release()
        try await store.flush()
        check(disk.count(.write) == 1, "An equal choice during its save was written again")
        check(try Data(contentsOf: replaced) == before, "A save can leave half a file")

        disk.hold(.write)
        store.set(\.server.workers, "3")
        await disk.reached()
        for index in 0..<100_000 { store.set(\.selectedTab, index % 2 == 0 ? .server : .background) }
        store.set(\.serverRunning, false)
        store.set(\.selectedTab, .settings)
        let live = store.value
        check(!live.serverRunning && live.selectedTab == .settings && disk.count(.write) == 2)
        disk.hold(.write)
        disk.release()
        for _ in 0..<5000 where disk.count(.write) < 3 { try await Task.sleep(for: .milliseconds(1)) }
        await disk.reached()
        check(store.value == live && store.savePending, "The end of a save changed newer values")
        check(try fixture.saved.serverRunning, "The first save did not write its own snapshot")
        disk.release()
        try await store.flush()
        check(disk.count(.write) == 3, "More than the running and the latest snapshot were written")
        check(try store.value == live && fixture.saved == live && !store.savePending)
        try fixture.end()
        print("PASS: a slow save blocks no edit; one write runs, only the latest snapshot waits, and its end changes no value")
    }

    static func failedSave() async throws {
        let fixture = try Fixture(example()), store = await fixture.loaded(), disk = fixture.disk
        let before = try fixture.bytes
        disk.fail(.write)
        store.set(\.background.silentAudio, false)
        store.set(\.serverRunning, false)
        _ = await failure { try await store.flush() }
        check(!store.value.background.silentAudio && !store.value.serverRunning, "A failed save undid Off")
        check(store.savePending && store.errorMessage!.hasPrefix("Settings could not be saved: "))
        check(try fixture.bytes == before)
        let writes = disk.count(.write)
        try await Task.sleep(for: .milliseconds(50))
        check(disk.count(.write) == writes, "A failed save repeats itself")
        disk.fail(.write, false)
        try await store.flush()
        check(try fixture.saved == store.value && !store.savePending && store.errorMessage == nil)

        // The failed save has replaced the file, and the user returns to the former value.
        let former = store.value
        disk.fail(.write)
        disk.hold(.write, afterwards: true)
        store.set(\.server.workers, "4")
        await disk.reached()
        disk.release()
        _ = await failure { try await store.flush() }
        disk.fail(.write, false)
        store.set(\.server.workers, former.server.workers)
        for _ in 0..<5000 where store.savePending { try await Task.sleep(for: .milliseconds(1)) }
        check(try store.value == former && fixture.saved == former && store.errorMessage == nil, "The failed save stayed in the file")

        // An actual error, and a repeated choice instead of a retry.
        let parked = fixture.folder.appendingPathComponent("parked")
        try FileManager.default.moveItem(at: fixture.file, to: parked)
        try FileManager.default.createDirectory(at: fixture.file, withIntermediateDirectories: false)
        store.set(\.background.continuousLocation, false)
        _ = await failure { try await store.flush() }
        _ = await failure { try await store.importFile(fixture.document(example(1))) }
        check(!store.value.background.continuousLocation && store.errorMessage != nil)
        try FileManager.default.removeItem(at: fixture.file)
        try FileManager.default.moveItem(at: parked, to: fixture.file)
        store.set(\.background.continuousLocation, false)
        try await store.flush()
        check(try fixture.saved == store.value && store.errorMessage == nil)

        // A retry during an import repeats the save after it.
        disk.fail(.write)
        store.set(\.server.workers, "5")
        _ = await failure { try await store.flush() }
        disk.hold(.pick)
        let document = try fixture.document(Data("not JSON".utf8))
        let task = Task { try await store.importFile(document) }
        await disk.reached()
        let retry = Task { try await store.flush() }
        await Task.yield()
        disk.fail(.write, false)
        disk.release()
        _ = await failure { try await task.value }
        try await retry.value
        check(try fixture.saved == store.value && store.errorMessage == nil)
        try fixture.end()
        print("PASS: a failed save is shown, keeps Off and the old file, and is repeated only by a choice or a retry")
    }

    static func imports() async throws {
        let fixture = try Fixture(example(1)), store = await fixture.loaded(), disk = fixture.disk
        let next = example(2)
        let padded = try next.encoded() + Data(repeating: 0x20, count: 70_000)
        for document in try [fixture.document(next), fixture.document(padded)] {
            try await store.importFile(document)
            check(try store.value == next && fixture.saved == next && store.change.origin == .imported)
            check(try fixture.bytes == next.encoded() && !store.savePending && store.errorMessage == nil && !store.isImporting)
            check(store.importFailure == nil)
        }
        // The values lie beyond 65,536 bytes, unlike the spaces above.
        var large = next
        large.background.periodicUDPEcho.destinations = (0..<65_536).map { "10.1.\($0 / 256).\($0 % 256)" }.joined(separator: ",")
        try await store.importFile(fixture.document(large))
        let relaunched = await fixture.loaded()
        check(store.value == large && relaunched.value == large, "A long file was cut")
        try await store.importFile(fixture.document(next))
        let before = store.change, bytes = try fixture.bytes
        var shown: String?
        let observation = store.objectWillChange.sink { _ in shown = store.importFailure }
        func refuse(_ document: URL, _ what: String) async throws {
            let reason = "The file was not imported. " + (await failure { try await store.importFile(document) })
            check(shown == reason && store.importFailure == reason, "Nobody learns why \(what) was refused")
            check(!reason.contains("another setting was changed"), "\(what) has the reason of a cancelled import")
            check(try store.value == next && store.change == before && fixture.bytes == bytes, "\(what) changed the settings")
            check(try !store.savePending && store.errorMessage == nil && fixture.backups.isEmpty)
        }
        for text in ["", "{", "[]", "{\"version\":99}", "not JSON"] { try await refuse(fixture.document(Data(text.utf8)), text) }
        for (path, value) in [(\AppSettings.server.listenPort, ""), (\.server.listenPort, "65536"), (\.server.workers, "0"),
                              (\.server.authPassword, ""), (\.server.authUsername, ""), (\.server.bindInterface, "en0\nauth:"),
                              (\.server.listenAddress, "\u{ffff}")] {
            var invalid = example(3)
            invalid[keyPath: path] = value
            try await refuse(fixture.document(invalid), "An invalid server configuration")
        }
        try await refuse(fixture.folder.appendingPathComponent("missing.json"), "A missing file")
        let valid = try fixture.document(example(3))
        for operation in [Disk.Operation.pick, .write] {
            disk.fail(operation)
            try await refuse(valid, "A failed \(operation)")
            disk.fail(operation, false)
        }
        let writes = disk.count(.write)
        try await store.flush()
        check(disk.count(.write) == writes, "A refused import left something to save")
        try await store.importFile(valid)
        check(store.importFailure == nil && store.value == example(3))
        observation.cancel()
        try fixture.end()
        print("PASS: an import replaces everything after it is validated and saved, or changes nothing")
    }

    /// Each choice is made while the chosen file is read, and again after the import is on the disk.
    static func newerChoices() async throws {
        var saved = example(1)
        saved.serverRunning = false
        saved.background = .init()
        let choices: [(SettingsStore) -> Void] = [
            { $0.set(\.serverRunning, false) },
            { $0.set(\.serverRunning, true); $0.set(\.serverRunning, false) },
            { $0.set(\.background.silentAudio, false) },
            { $0.set(\.background.continuousLocation, false) },
            { $0.set(\.background.periodicUDPEcho.enabled, false) },
            { $0.set(\.server.authPassword, "edited") }]
        for operation in [Disk.Operation.pick, .write] {
            for choose in choices {
                let fixture = try Fixture(saved), store = await fixture.loaded()
                fixture.disk.hold(operation, afterwards: operation == .write)
                let document = try fixture.document(example(2))
                let task = Task { try await store.importFile(document) }
                await fixture.disk.reached()
                check(store.isImporting)
                choose(store)
                let live = store.value
                fixture.disk.release()
                let reason = await failure { try await task.value }
                check(reason.contains("another setting was changed") && store.importFailure?.hasSuffix(reason) == true,
                      "The user does not learn why the import ended: " + reason)
                try await store.flush()
                check(try store.value == live && fixture.saved == live, "A late import changed a newer choice")
                check(!store.isImporting && store.errorMessage == nil && store.serverRunningChange.origin != .imported)
                try fixture.end()
            }
        }
        // Without a former file none is left behind, even if the newer choice cannot be saved.
        let empty = try Fixture(), former = "background.silentAudio"
        empty.defaults.set(true, forKey: former)
        empty.disk.fail(.write)
        let first = await empty.loaded()
        _ = await failure { try await first.flush() }
        let chosen = try empty.document(example(2))
        check(!(await failure { try await first.importFile(chosen) }).contains("rollback"), "There was no file to remove")
        empty.disk.fail(.write, false)
        empty.disk.hold(.write, afterwards: true)
        let superseded = Task { try await first.importFile(chosen) }
        await empty.disk.reached()
        first.set(\.serverRunning, false)
        empty.disk.fail(.write)
        empty.disk.release()
        _ = await failure { try await superseded.value }
        _ = await failure { try await first.flush() }
        check(!FileManager.default.fileExists(atPath: empty.file.path), "The next launch would find a rejected import")
        check(empty.defaults.bool(forKey: former), "A rejected import discarded the former switches")
        try empty.end()

        // The former file comes back even if it could not be read.
        let corrupt = Data("not JSON".utf8)
        let fixture = try Fixture(corrupt), store = await fixture.loaded()
        fixture.disk.hold(.write, afterwards: true)
        let document = try fixture.document(example(2))
        let task = Task { try await store.importFile(document) }
        await fixture.disk.reached()
        store.set(\.background.silentAudio, false)
        store.retryLoad()
        check(store.loadState == .failed && !store.canRetryLoad, "The file is read again while an import has replaced it")
        fixture.disk.release()
        _ = await failure { try await task.value }
        check(try fixture.bytes == corrupt && store.loadState == .failed && store.canRetryLoad)
        try fixture.end()
        print("PASS: a choice made during an import wins, also an equal Off, and the import says why it ended")
    }

    static func tabs() async throws {
        // The second time the user returns to the tab of the import. The last time no tab is opened meanwhile.
        for (operation, opened) in [(Disk.Operation.pick, [AppSettings.Tab.statistics]),
                                    (.write, [.statistics, .settings]), (.write, [])] {
            let fixture = try Fixture(example(1)), store = await fixture.loaded()
            store.set(\.selectedTab, .settings)
            try await store.flush()
            fixture.disk.hold(operation, afterwards: operation == .write)
            let document = try fixture.document(example(2))
            let task = Task { try await store.importFile(document) }
            await fixture.disk.reached()
            for tab in opened { store.set(\.selectedTab, tab) }
            check(store.isImporting)
            fixture.disk.release()
            try await task.value
            var expected = example(2)
            expected.selectedTab = opened.last ?? expected.selectedTab
            check(store.value == expected && store.change.origin == .imported, "Opening a tab changed the import")
            try await store.flush()
            check(try fixture.saved == expected && !store.savePending)
            try fixture.end()
        }
        print("PASS: opening a tab does not cancel an import, and the opened tab stays")
    }

    static func severalImports() async throws {
        for last in [try example(3).encoded(), Data("not JSON".utf8)] {
            let fixture = try Fixture(example(1)), store = await fixture.loaded()
            let documents = try [fixture.document(example(2)), fixture.document(example(2)), fixture.document(last)]
            fixture.disk.hold(.pick)
            let first = Task { try await store.importFile(documents[0]) }
            await fixture.disk.reached()
            let second = Task { try await store.importFile(documents[1]) }
            await Task.yield()
            let third = Task { try await store.importFile(documents[2]) }
            await Task.yield()
            fixture.disk.release()
            _ = await failure { try await first.value }
            _ = await failure { try await second.value }
            var reason: String?
            do { try await third.value } catch { reason = "The file was not imported. " + error.localizedDescription }
            check((reason == nil) == (last.first == UInt8(ascii: "{")))
            check(store.importFailure == reason, "An older import reports beside the last one")
            try await store.flush()
            let expected = example(reason == nil ? 3 : 1)
            check(try store.value == expected && fixture.saved == expected)
            check(fixture.disk.count(.pick) == 2, "A superseded import was read")
            try fixture.end()
        }

        let fixture = try Fixture(example(1))
        fixture.disk.hold(.load)
        let store = fixture.store()
        var origins: [SettingsStore.Origin] = []
        let observation = store.objectWillChange.sink { _ in
            if store.loadState == .ready, origins.last != store.change.origin { origins.append(store.change.origin) }
        }
        let document = try fixture.document(example(2))
        let task = Task { try await store.importFile(document) }
        await fixture.disk.reached()
        fixture.disk.release()
        try await task.value
        check(try store.value == example(2) && fixture.saved == example(2) && origins == [.load, .imported])
        observation.cancel()
        try fixture.end()
        print("PASS: of several imports the last one counts, and one that starts during loading follows it")
    }

    /// What a screen could still send while it shows the defaults instead of the saved values.
    static func editDefaults(_ store: SettingsStore) {
        store.set(\.server.workers, "8")
        store.binding(\.server).wrappedValue.listenPort = "10801"
        store.set(\.background.periodicUDPEcho, .init(enabled: false, destinations: "1.1.1.1", period: "5"))
        store.set(\.background.periodicUDPEcho.period, "5")
        store.set(\.background, .init())
        store.set(\AppSettings.self, AppSettings())
    }

    static func beforeLoading() async throws {
        let saved = example()
        var fixture = try Fixture(saved)
        fixture.disk.hold(.load)
        var store = fixture.store()
        editDefaults(store)
        check(store.loadState == .loading && store.value == AppSettings() && !store.savePending)
        store.set(\.background.silentAudio, false)
        store.set(\.serverRunning, false)
        store.set(\.selectedTab, .settings)
        await fixture.disk.reached()
        fixture.disk.release()
        await store.whenLoaded()
        var expected = saved
        expected.background.silentAudio = false
        expected.serverRunning = false
        expected.selectedTab = .settings
        check(store.value == expected, "Choices and saved values were not combined")
        try await store.flush()
        check(try fixture.saved == expected)
        try fixture.end()

        fixture = try Fixture(saved)
        fixture.disk.hold(.load)
        store = fixture.store()
        store.set(\.background.silentAudio, true)
        await fixture.disk.reached()
        fixture.disk.release()
        try await store.flush()
        check(store.value == saved && !store.savePending && fixture.disk.count(.write) == 0, "An equal choice rewrote the file")
        try fixture.end()
        print("PASS: before the saved settings are known, switches and the tab are kept and nothing can store defaults")
    }

    static func failedLoad() async throws {
        let saved = example()
        let fixture = try Fixture(saved), disk = fixture.disk
        fixture.defaults.set(true, forKey: "background.silentAudio")
        disk.fail(.load)
        let store = await fixture.loaded()
        check(store.loadState == .failed && store.value == AppSettings(), "An unreadable file was taken for a first launch")
        check(store.errorMessage!.hasPrefix("Settings could not be loaded: "))
        check(store.errorMessage!.contains(" The saved file is unchanged. Until it can be read, the locked inputs show defaults, "))
        editDefaults(store)
        store.set(\.background.silentAudio, false)
        store.set(\.selectedTab, .settings)
        store.retryLoad()
        await store.whenLoaded()
        _ = await failure { try await store.flush() }
        check(try store.loadState == .failed && fixture.saved == saved && disk.count(.write) == 0 && disk.count(.load) == 2)
        check(fixture.defaults.bool(forKey: "background.silentAudio"))
        disk.fail(.load, false)
        store.retryLoad()
        await store.whenLoaded()
        var expected = saved
        expected.background.silentAudio = false
        expected.selectedTab = .settings
        check(store.loadState == .ready && store.value == expected && store.errorMessage == nil, "Defaults replaced saved values")
        try await store.flush()
        check(try fixture.saved == expected && store.change.origin == .load)
        store.retryLoad()
        check(store.loadState == .ready, "Loaded settings were read again")
        try fixture.end()

        // Real files that cannot be read, and the import that replaces one.
        let corrupt = Data("not JSON".utf8)
        for data in [corrupt, Data(), try saved.encoded() + Data("x".utf8)] {
            let fixture = try Fixture(data)
            fixture.defaults.set(true, forKey: "background.continuousLocation")
            let store = await fixture.loaded()
            _ = await failure { try await store.flush() }
            _ = await failure { try await store.importFile(fixture.document(corrupt)) }
            check(try store.loadState == .failed && fixture.bytes == data && !store.value.background.continuousLocation)
            try await store.importFile(fixture.document(saved))
            check(try store.loadState == .ready && store.value == saved && fixture.saved == saved && store.errorMessage == nil)
            check(fixture.defaults.bool(forKey: "background.continuousLocation"), "A repaired file started the migration")
            try fixture.end()
        }
        try await unreadable(saved, "a link to itself") { file in
            let parked = file.deletingLastPathComponent().appendingPathComponent("parked")
            try FileManager.default.moveItem(at: file, to: parked)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: file)
        } repair: { file in
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: file.deletingLastPathComponent().appendingPathComponent("parked"), to: file)
        }
        try await unreadable(saved, "a folder without permission", denied: true) { file in
            let folder = file.deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder)
        } repair: { file in
            let folder = file.deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
        }
        print("PASS: a failed load changes no file, takes no defaults, and ends by a retry or a valid import")
    }

    static func unreadable(_ saved: AppSettings, _ name: String, denied: Bool = false,
                           spoil: (URL) throws -> Void, repair: (URL) throws -> Void) async throws {
        let fixture = try Fixture(saved)
        fixture.defaults.set(true, forKey: "background.silentAudio")
        try spoil(fixture.file)
        if (try? Data(contentsOf: fixture.file)) != nil {
            print("NOT RUN: this user can read \(name)")
            try repair(fixture.file)
        } else {
            let store = await fixture.loaded()
            check(store.loadState == .failed && store.value == AppSettings(), "\(name) was taken for a first launch")
            if denied {
                _ = await failure { try await store.importFile(fixture.document(example(1))) }
                check(store.loadState == .failed && store.value == AppSettings(), "An import replaced settings that it cannot keep")
            }
            try repair(fixture.file)
            store.retryLoad()
            await store.whenLoaded()
            check(try store.value == saved && fixture.bytes == saved.encoded())
        }
        try fixture.end()
    }

    static func leftoverCopy() async throws {
        for (data, remaining) in [(try example().encoded(), 0), (Data("not JSON".utf8), 1)] {
            let fixture = try Fixture(data)
            let copy = fixture.file.deletingLastPathComponent().appendingPathComponent(".settings-\(UUID().uuidString).backup")
            try example(1).encoded().write(to: copy)
            _ = await fixture.loaded()
            check(try fixture.bytes == data)
            try fixture.end(backups: remaining)
        }
        print("PASS: the copy of an interrupted import is removed at the next start, but not beside an unreadable file")
    }

    /// An observer that changes the value it is told about must have the last word.
    static func observers() async throws {
        let cases: [(name: String, moment: (SettingsStore) -> Bool, work: (SettingsStore, URL) async throws -> Void)] = [
            ("an edit", { $0.value.serverRunning }, { store, _ in store.set(\.serverRunning, true) }),
            ("a save", { $0.value.serverRunning && !$0.savePending },
             { store, _ in store.set(\.serverRunning, true); try await store.flush() }),
            ("an import", { $0.change.origin == .imported }, { store, url in try await store.importFile(url) })]
        for (name, moment, work) in cases {
            var saved = example(1)
            saved.serverRunning = false
            let fixture = try Fixture(saved), store = await fixture.loaded()
            var armed = true
            let observation = store.objectWillChange.sink { _ in
                if armed, moment(store) { armed = false; store.set(\.serverRunning, false) }
            }
            try await work(store, fixture.document(example(2)))
            check(!armed && !store.value.serverRunning, "The notification of \(name) undid a newer choice")
            try await store.flush()
            check(try !fixture.saved.serverRunning && fixture.saved == store.value)
            observation.cancel()
            try fixture.end()
        }
        let fixture = try Fixture(example())
        fixture.disk.hold(.load)
        let store = fixture.store()
        var armed = true
        let observation = store.objectWillChange.sink { _ in
            if armed, store.loadState == .ready {
                armed = false
                check(store.value == example() && !store.savePending && store.errorMessage == nil, "A partial state is visible")
                store.set(\.serverRunning, false)
            }
        }
        await fixture.disk.reached()
        fixture.disk.release()
        await store.whenLoaded()
        try await store.flush()
        check(try !armed && !store.value.serverRunning && !fixture.saved.serverRunning)
        observation.cancel()
        try fixture.end()
        print("PASS: observers see complete states, and their own choices stay")
    }

    static func startAndStop() async throws {
        let fixture = try Fixture(example()), store = await fixture.loaded()
        let loaded = store.change
        check(loaded.origin == .load && store.serverRunningChange == loaded)
        store.set(\.selectedTab, .settings)
        store.set(\.server.listenPort, "45678")
        store.set(\.background.silentAudio, false)
        check(store.serverRunningChange == loaded, "An edit of another field counts as Start or Stop")
        store.set(\.serverRunning, false)
        let stop = store.serverRunningChange
        check(stop == store.change && stop.origin == .user)
        store.set(\.serverRunning, false)
        check(store.serverRunningChange != stop && store.serverRunningChange == store.change)
        try await store.importFile(fixture.document(example(1)))
        let imported = store.serverRunningChange
        check(imported == store.change && imported.origin == .imported)
        try await store.importFile(fixture.document(example(1)))
        check(store.serverRunningChange != imported, "A second import of the same file is not a new request")
        try fixture.end()
        print("PASS: the store knows the latest Start or Stop, and whether it was made, loaded or imported")
    }

    /// The import is on the disk. Its write fails after that, or a newer choice supersedes it, and
    /// the former file cannot be put back.
    static func failedRollback() async throws {
        let cases = try [example(1).encoded(), Data("not JSON".utf8)].flatMap { [($0, true), ($0, false)] }
        for (original, failingWrite) in cases {
            let fixture = try Fixture(original), store = await fixture.loaded(), disk = fixture.disk
            let failed = store.loadState == .failed
            disk.fail(.write, failingWrite)
            let document = try fixture.document(example(2)), parked = fixture.folder.appendingPathComponent("parked")
            disk.hold(.write, afterwards: true)
            let task = Task { try await store.importFile(document) }
            await disk.reached()
            try FileManager.default.moveItem(at: fixture.file, to: parked)
            try FileManager.default.createDirectory(at: fixture.file, withIntermediateDirectories: false)
            if !failingWrite { store.set(\.background.silentAudio, false) }
            let live = store.value
            disk.release()
            _ = await failure { try await task.value }
            // The live values are to replace the refused import, which is still impossible.
            _ = await failure { try await store.flush() }
            disk.fail(.write, false)
            try FileManager.default.removeItem(at: fixture.file)
            try FileManager.default.moveItem(at: parked, to: fixture.file)
            check(try fixture.saved == example(2) && store.value == live && store.savePending && store.errorMessage != nil)
            let copies = try fixture.backups
            check(try copies.count == 1 && Data(contentsOf: copies[0]) == original, "The former file is lost")
            if failed {
                store.retryLoad()
                _ = await failure { try await store.flush() }
                store.set(\.serverRunning, false)
                _ = await failure { try await store.importFile(fixture.document(Data("not JSON".utf8))) }
                check(store.loadState == .failed && disk.count(.load) == 1, "A refused import was adopted by a retry")
                check(!store.canRetryLoad && store.errorMessage!.contains(". Import a valid configuration"))
                try await store.importFile(fixture.document(example(3)))
                check(try store.loadState == .ready && store.value == example(3) && fixture.saved == example(3))
            } else {
                try await store.flush()
                check(try store.value == live && fixture.saved == live, "The refused import stayed on the disk")
            }
            check(store.errorMessage == nil && !store.savePending)
            check(try Data(contentsOf: copies[0]) == original)
            try fixture.end(backups: 1)
        }

        let fixture = try Fixture(example(1)), store = await fixture.loaded()
        let document = try fixture.document(example(2))
        fixture.disk.hold(.write, afterwards: true)
        let task = Task { try await store.importFile(document) }
        await fixture.disk.reached()
        try FileManager.default.removeItem(at: fixture.backups[0])
        fixture.disk.release()
        do { try await task.value } catch { preconditionFailure("A committed import counts as failed: \(error)") }
        check(try store.value == example(2) && fixture.saved == example(2) && !store.savePending && store.errorMessage == nil)
        try await store.flush()
        check(fixture.disk.count(.write) == 1, "A committed import was written again")
        try fixture.end()
        print("PASS: an import that cannot be undone is shown, and a retry or a valid import replaces it")
    }

    static func coordination() async throws {
        #if os(Linux)
        let fixture = try Fixture(example(1)), store = await fixture.loaded()
        let chosen = try fixture.document(Data("not JSON".utf8)), actual = try fixture.document(example(2))
        let missing = fixture.folder.appendingPathComponent("missing.json")
        let both = ["start " + chosen.lastPathComponent, "stop " + chosen.lastPathComponent]
        let failing = NSError(domain: "Provider", code: 1)
        defer { Provider.answer = { url, _, read in read(url) }; Provider.grantsScope = true }
        for answer: Provider.Answer in [{ _, error, _ in error!.pointee = failing },
                                        { _, error, read in read(actual); error!.pointee = failing },
                                        { _, _, _ in }, { _, _, read in read(missing) }] {
            Provider.answer = answer
            Provider.scopes = []
            _ = await failure { try await store.importFile(chosen) }
            check(try store.value == example(1) && fixture.saved == example(1) && Provider.scopes == both)
        }
        Provider.answer = { _, _, read in read(actual) }
        for grants in [true, false] {
            Provider.grantsScope = grants
            Provider.scopes = []
            try await store.importFile(chosen)
            check(store.value == example(2), "The file of the provider was not read")
            check(Provider.scopes == (grants ? both : [both[0]]), "The access to the chosen file is not balanced")
        }

        // A provider that does not answer. The second time the newer choice comes just before the wait.
        let wait = DispatchSemaphore(value: 0)
        Provider.cancelled = { wait.signal() }
        defer { Provider.created = {}; Provider.cancelled = {} }
        for early in [false, true] {
            Provider.created = { if early { DispatchQueue.main.sync { store.set(\.serverRunning, true) } } }
            Provider.answer = { _, error, _ in
                if !early { DispatchQueue.main.sync { store.set(\.serverRunning, false) } }
                check(wait.wait(timeout: .now() + 5) == .success, "A cancelled import still waits for its provider")
                error!.pointee = failing
            }
            let reason = await failure { try await store.importFile(chosen) }
            check(reason.contains("another setting was changed"), "The end of the wait hides its reason")
            try await store.flush()
            check(try fixture.saved.serverRunning == early && !store.isImporting)
        }
        try fixture.end()
        print("PASS: an import reads the file that the provider names, gives its access back, and stops waiting when it is cancelled")
        #else
        print("NOT RUN: Linux alone replaces the document provider")
        #endif
    }

    static func sequence() async throws {
        let fixture = try Fixture()
        var store = await fixture.loaded(), random: UInt64 = 27
        for index in 0..<200 {
            random = random &* 6364136223846793005 &+ 1
            var next = example(index)
            next.server.authPassword = random % 3 == 0 ? "\u{ac00}" : "\u{1100}\u{1161}"
            next.serverRunning = random % 2 == 0
            next.selectedTab = [.server, .statistics, .background, .settings][Int(random >> 32) % 4]
            if random % 5 < 3 { try await store.importFile(fixture.document(next)) } else { store.set(\AppSettings.self, next) }
            try await store.flush()
            check(try store.value == next && fixture.saved == next)
            if index % 4 == 0 { store = await fixture.loaded(); check(store.value == next) }
        }
        try fixture.end()
        print("PASS: 200 edits, imports and restarts in a row keep complete settings")
    }
}
