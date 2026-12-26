import SwiftUI
#if canImport(Combine)
import Combine
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Live state belongs to MainActor. One storage operation and one latest pending
/// snapshot are retained; no file operation or queue wait runs on MainActor.
@MainActor
final class SettingsStore: @MainActor ObservableObject {
    enum LoadState: Equatable { case loading, ready, failed }
    enum Origin: Equatable, Sendable { case user, load, imported }
    struct Change: Equatable, Sendable {
        let revision: UInt64
        let origin: Origin
    }
    private(set) var value = AppSettings()
    private(set) var errorMessage: String?
    private(set) var loadState = LoadState.loading
    private(set) var savePending = false
    private(set) var change = Change(revision: 0, origin: .load)
    /// The latest Start/Stop choice. An edit of another field does not replace it.
    private(set) var serverRunningChange = Change(revision: 0, origin: .load)
    /// What went wrong with the import of the last chosen file, until the user has read it.
    /// An import can outlive the window in which its file was chosen.
    private(set) var importFailure: String?
    var isImporting: Bool { pendingImport != nil || activeImport != nil }
    /// Why the values shown cannot be edited yet.
    var lockReason: String? { loadState == .ready ? nil : errorMessage ?? "Loading saved settings..." }

    struct Storage: Sendable {
        var read: @Sendable (URL) throws -> Data = { try SettingsStore.read($0) }
        var write: @Sendable (Data, URL) throws -> Void = { try SettingsStore.write($0, $1) }
        var imported: @Sendable (URL, NSFileCoordinator) throws -> Data = { try SettingsStore.readImported($0, $1) }
    }
    private struct Import: Sendable {
        let file: URL
        let cancellation = Cancellation()
        let number: Int
        let receipt: CheckedContinuation<Void, Error>?
    }
    /// Cancellation is accepted synchronously, including while file I/O is blocked.
    /// It ends the wait for a file provider, which would hold up every later save.
    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var coordinator: NSFileCoordinator?
        func cancel() {
            lock.lock(); cancelled = true; let waiting = coordinator; lock.unlock()
            waiting?.cancel()
        }
        func willWait(with new: NSFileCoordinator) throws {
            lock.lock(); coordinator = new; lock.unlock()
            try check()
        }
        func check() throws {
            lock.lock(); let stopped = cancelled; lock.unlock()
            if stopped { throw SettingsError.superseded }
        }
    }
    /// UserDefaults is thread-safe. This immutable reference is only used by the
    /// storage lane, including legacy reads and removal after a successful write.
    private final class Legacy: @unchecked Sendable {
        let defaults: UserDefaults
        init(_ defaults: UserDefaults) { self.defaults = defaults }
        func migrated() -> AppSettings {
            var result = AppSettings()
            result.background.continuousLocation = defaults.bool(forKey: "background.continuousLocation")
            result.background.silentAudio = defaults.bool(forKey: "background.silentAudio")
            return result
        }
        func clear() {
            defaults.removeObject(forKey: "background.continuousLocation")
            defaults.removeObject(forKey: "background.silentAudio")
        }
    }
    private struct Loaded: Sendable { let value: AppSettings; let migrated: Bool }
    private struct Prepared: Sendable { let value: AppSettings; let backup: URL? }
    private struct RollbackFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // The inputs and a restored Start wait for the first read.
    private let io = DispatchQueue(label: "Socks5.settings.io", qos: .userInitiated)
    private let fileURL: URL
    private let storage: Storage
    private let legacy: Legacy
    private var migrationPending = false
    private var busy = false
    private var durable: AppSettings?
    private var saving: AppSettings?
    private var pending: AppSettings?
    private var pendingImport: Import?
    private var activeImport: Import?
    private var importCount = 0
    private var fileRequest: UUID?
    /// The tab opened since the last import was requested. It is newer than the one in the file.
    private var openedTab: AppSettings.Tab?
    private var earlyEdits: [PartialKeyPath<AppSettings>: (inout AppSettings) -> Void] = [:]
    private var flushWaiters: [CheckedContinuation<Void, Error>] = []
    private var storageFailure: Error?

    // @Published sends from willSet: a subscriber's newer edit could be overwritten
    // when the outer assignment resumes. Commit all fields before notifying, and
    // advance this comparison before callbacks so synchronous reentry stays current.
    let objectWillChange = ObservableObjectPublisher()
    private struct ViewState: Equatable {
        let value: AppSettings
        let error: String?
        let load: LoadState
        let pending: Bool
        let change: Change
        let serverRunning: Change
        let importing: Bool
        let importFailure: String?
    }
    private var lastPublished = ViewState(value: AppSettings(), error: nil, load: .loading,
        pending: false, change: Change(revision: 0, origin: .load),
        serverRunning: Change(revision: 0, origin: .load), importing: false, importFailure: nil)

    private func publishChanges() {
        let next = ViewState(value: value, error: errorMessage, load: loadState,
            pending: savePending, change: change, serverRunning: serverRunningChange,
            importing: isImporting, importFailure: importFailure)
        guard next != lastPublished else { return }
        lastPublished = next
        objectWillChange.send()
    }

    init(fileURL: URL? = nil, legacy: UserDefaults = .standard, storage: Storage = Storage()) {
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory,
            in: .userDomainMask)[0].appendingPathComponent("Socks5/settings.json")
        self.legacy = Legacy(legacy)
        self.storage = storage
        load()
    }

    func binding<Value>(_ path: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(get: { self.value[keyPath: path] }, set: { self.set(path, $0) })
    }

    /// Until the saved settings are known, only a switch or a tab is accepted: it means the same
    /// whatever the saved value is. A text or a group would carry the defaults shown meanwhile.
    func set<Value>(_ path: WritableKeyPath<AppSettings, Value>, _ newValue: Value) {
        guard loadState == .ready || newValue is Bool || newValue is AppSettings.Tab else { return }
        // Even an unchanged explicit Off invalidates a delayed import. A tab does not.
        if path != \AppSettings.selectedTab { supersedeImports() }
        var next = value
        next[keyPath: path] = newValue
        value = next
        change = Change(revision: change.revision + 1, origin: .user)
        if path == \AppSettings.serverRunning { serverRunningChange = change }
        if path == \AppSettings.selectedTab { openedTab = next.selectedTab }
        if loadState == .ready {
            // Coalesce into the running snapshot too. A repeated choice/flush must
            // not enqueue a duplicate write; returning to an older durable value
            // still requires a write if a different snapshot is already in flight.
            pending = next == saving || (saving == nil && next == durable && storageFailure == nil) ? nil : next
            savePending = saving != nil || pending != nil
        } else {
            earlyEdits[path] = { $0[keyPath: path] = newValue }
            savePending = true
        }
        pump()
    }

    /// An import must end first. After a failed rollback the file can hold a rejected import,
    /// which only a validated explicit import may replace; a read would silently adopt it.
    var canRetryLoad: Bool { loadState == .failed && !busy && !(storageFailure is RollbackFailure) }

    /// Reads the file again after a failure. The app does this whenever it becomes active.
    func retryLoad() {
        if canRetryLoad { load() }
    }

    /// Repeats a failed save and reports when the storage has nothing left to do. Edits never wait for it.
    func flush() async throws {
        if loadState == .ready, saving == nil, pending == nil, savePending { pending = value }
        try await withCheckedThrowingContinuation { (receipt: CheckedContinuation<Void, Error>) in
            flushWaiters.append(receipt)
            pump()
        }
    }

    /// A file request outlives its window, so a discarded picker cannot supersede a newer one.
    func beginFileRequest() -> UUID {
        let request = UUID()
        fileRequest = request
        return request
    }

    func isCurrentFileRequest(_ request: UUID?) -> Bool {
        request != nil && fileRequest == request
    }

    /// Register the choice before returning from the picker callback. The disk work remains asynchronous.
    func requestImport(_ url: URL, request: UUID) {
        guard isCurrentFileRequest(request) else { return }
        beginImport(url, receipt: nil)
    }

    /// Validation and storage both run off MainActor. A successful import is
    /// published only after its file commit and if no later choice supersedes it.
    func importFile(_ url: URL) async throws {
        try await withCheckedThrowingContinuation { (receipt: CheckedContinuation<Void, Error>) in
            beginImport(url, receipt: receipt)
        }
    }

    private func beginImport(_ url: URL, receipt: CheckedContinuation<Void, Error>?) {
        importCount += 1
        importFailure = nil
        supersedeImports()
        openedTab = nil
        pendingImport = Import(file: url, number: importCount, receipt: receipt)
        pump()
    }

    private func endImport(_ request: Import, error: Error? = nil) {
        if let error {
            // A file that was chosen meanwhile reports its own outcome.
            if request.number == importCount {
                importFailure = "The file was not imported. " + error.localizedDescription
            }
            request.receipt?.resume(throwing: error)
        } else {
            request.receipt?.resume()
        }
    }

    /// The user has read `importFailure`.
    func clearImportFailure() {
        importFailure = nil
        publishChanges()
    }

    private func supersedeImports() {
        activeImport?.cancellation.cancel()
        if let old = pendingImport {
            pendingImport = nil
            endImport(old, error: SettingsError.superseded)
        }
    }

    private func load() {
        defer { publishChanges() }
        busy = true
        loadState = .loading
        let target = fileURL, source = storage, legacy = legacy
        io.async { [self] in
            let result = Result { () throws -> Loaded in
                do {
                    let value = try AppSettings.decoded(source.read(target))
                    Self.removeBackups(beside: target)
                    return Loaded(value: value, migrated: false)
                } catch let error as CocoaError where Self.missing(error) {
                    return Loaded(value: legacy.migrated(), migrated: true)
                }
            }
            DispatchQueue.main.async { [self] in
                busy = false
                switch result {
                case .success(let loaded):
                    var next = loaded.value
                    for edit in earlyEdits.values { edit(&next) }
                    earlyEdits.removeAll()
                    durable = loaded.migrated ? nil : loaded.value
                    migrationPending = loaded.migrated
                    // Always replace the provisional pending state. An early edit
                    // may equal the file and need no write at all after this merge.
                    pending = next != durable ? next : nil
                    savePending = pending != nil
                    value = next
                    change = Change(revision: change.revision + 1, origin: .load)
                    serverRunningChange = change
                    storageFailure = nil
                    errorMessage = nil
                    loadState = .ready
                case .failure(let error):
                    // Never turn an inaccessible/corrupt existing file into a default save.
                    storageFailure = error
                    errorMessage = "Settings could not be loaded: \(error.localizedDescription) " +
                        "The saved file is unchanged. Until it can be read, the locked inputs show defaults, and " +
                        "neither Start nor Export works. The app tries again when it becomes active. " +
                        "The Settings tab can also retry, or import a JSON file that replaces the saved one."
                    loadState = .failed
                }
                pump()
            }
        }
    }

    private func pump() {
        defer { publishChanges() }
        guard !busy else { return }
        if loadState == .ready, let next = pending {
            pending = nil
            saving = next
            busy = true
            let target = fileURL, source = storage, cleanup = migrationPending ? legacy : nil
            io.async { [self] in
                let result = Result { try source.write(next.encoded(), target); cleanup?.clear() }
                DispatchQueue.main.async { [self] in
                    busy = false
                    saving = nil
                    switch result {
                    case .success:
                        durable = next
                        if cleanup != nil { migrationPending = false }
                        savePending = pending != nil
                        if !savePending { storageFailure = nil; errorMessage = nil }
                    case .failure(let error):
                        savePending = true
                        storageFailure = error
                        errorMessage = "Settings could not be saved: \(error.localizedDescription)"
                    }
                    pump()
                }
            }
        } else if let request = pendingImport {
            pendingImport = nil
            busy = true
            activeImport = request
            let target = fileURL, source = storage
            io.async { [self] in
                let result = Result { try Self.prepare(request, target: target, storage: source) }
                DispatchQueue.main.async { [self] in finishImport(request, result) }
            }
        } else {
            let waiters = flushWaiters; flushWaiters.removeAll()
            for waiter in waiters {
                if let failure = storageFailure { waiter.resume(throwing: failure) }
                else { waiter.resume() }
            }
        }
    }

    private func failedRollback(_ error: Error) {
        // The target may still contain a rejected import. Its previous durable
        // identity cannot suppress an explicit retry of the current live value.
        durable = nil
        savePending = true
        let failure = (error as? RollbackFailure) ??
            RollbackFailure(message: "Import rollback failed: \(error.localizedDescription)")
        storageFailure = failure
        errorMessage = failure.localizedDescription + (loadState == .failed ?
            " Import a valid configuration to replace the uncertain file." : "")
    }

    private func finishImport(_ request: Import, _ result: Result<Prepared, Error>) {
        defer { publishChanges() }
        switch result {
        case .failure(let error):
            busy = false
            activeImport = nil
            if error is RollbackFailure { failedRollback(error) }
            endImport(request, error: error)
            pump()
        case .success(let prepared):
            let rejection: Error?
            do { try request.cancellation.check(); rejection = nil }
            catch { rejection = error }
            if rejection == nil {
                // This is the import's linearization point. A subsequent edit may
                // supersede it, but no later completion can republish this snapshot.
                var next = prepared.value
                if let openedTab { next.selectedTab = openedTab }
                durable = prepared.value
                pending = next == durable ? nil : next
                earlyEdits.removeAll()
                savePending = pending != nil
                storageFailure = nil
                errorMessage = nil
                value = next
                change = Change(revision: change.revision + 1, origin: .imported)
                serverRunningChange = change
                loadState = .ready
            }
            let target = fileURL, legacy = legacy
            let cleanupMigration = rejection == nil && migrationPending
            io.async { [self] in
                let cleanup = Result {
                    if rejection != nil { try Self.rollback(prepared.backup, target: target) }
                    // A copy that stays is removed at the next launch.
                    else if let backup = prepared.backup { try? FileManager.default.removeItem(at: backup) }
                    if cleanupMigration { legacy.clear() }
                }
                DispatchQueue.main.async { [self] in
                    busy = false
                    activeImport = nil
                    if case .failure(let error) = cleanup {
                        failedRollback(error)
                        endImport(request, error: error)
                    } else {
                        if cleanupMigration { migrationPending = false }
                        endImport(request, error: rejection)
                    }
                    pump()
                }
            }
        }
    }

    private nonisolated static func prepare(_ request: Import, target: URL, storage: Storage) throws -> Prepared {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        try request.cancellation.willWait(with: coordinator)
        let data = Result { try storage.imported(request.file, coordinator) }
        // A cancelled wait is an error, too. It must not hide the newer choice that ended the import.
        try request.cancellation.check()
        let next = try AppSettings.decoded(data.get())
        _ = try next.server.configuration()
        let encoded = try next.encoded()
        try request.cancellation.check()
        let directory = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent(".settings-\(UUID().uuidString).backup")
        var backup: URL?
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
            guard let type = attributes[.type] as? FileAttributeType,
                  type == .typeRegular || type == .typeSymbolicLink else {
                throw SettingsError.invalid("The settings destination is not a file.")
            }
            try FileManager.default.copyItem(at: target, to: copy)
            backup = copy
        } catch let error as CocoaError where missing(error) { }
        do { try request.cancellation.check() }
        catch {
            if let backup { try FileManager.default.removeItem(at: backup) }
            throw error
        }
        do { try storage.write(encoded, target) }
        catch {
            do { try rollback(backup, target: target) }
            catch { throw RollbackFailure(message: "Import rollback failed: \(error.localizedDescription)") }
            throw error
        }
        return Prepared(value: next, backup: backup)
    }

    /// An import that was interrupted by the end of the app leaves a copy of the former settings.
    private nonisolated static func removeBackups(beside target: URL) {
        let folder = target.deletingLastPathComponent()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasPrefix(".settings-") && name.hasSuffix(".backup") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private nonisolated static func rollback(_ backup: URL?, target: URL) throws {
        if let backup {
            // Same directory/filesystem: atomically restore the original file or
            // symlink, including an unreadable former configuration.
            guard rename(backup.path, target.path) == 0 else {
                throw SettingsError.invalid(String(cString: strerror(errno)) + ".")
            }
        } else {
            do { try FileManager.default.removeItem(at: target) }
            catch let error as CocoaError where missing(error) { }
        }
    }
    private nonisolated static func missing(_ error: CocoaError) -> Bool {
        error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }
    private nonisolated static func read(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try file.readToEnd() ?? Data()
    }
    private nonisolated static func write(_ data: Data, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try data.write(to: url, options: options)
    }
    private nonisolated static func readImported(_ url: URL, _ coordinator: NSFileCoordinator) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { url in
            result = Result { try read(url) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw SettingsError.invalid("The settings file could not be read.") }
        return try result.get()
    }
}
