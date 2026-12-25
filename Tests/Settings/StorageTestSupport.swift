import Foundation

/// Like precondition, for conditions that can throw.
func check(_ condition: Bool, _ requirement: String = "", file: StaticString = #file, line: UInt = #line) {
    precondition(condition, requirement, file: file, line: line)
}

/// The store's own file operations. A test can hold the next one of a kind and let them fail,
/// also after the work is done if it is held there.
final class Disk: @unchecked Sendable {
    enum Operation { case load, pick, write }
    private let condition = NSCondition()
    private var counts: [Operation: Int] = [:]
    private var failing: Set<Operation> = []
    private var hold: (operation: Operation, afterwards: Bool)?
    private var held = false, released = false, running = false

    func count(_ operation: Operation) -> Int { condition.withLock { counts[operation] ?? 0 } }
    func fail(_ operation: Operation, _ fails: Bool = true) {
        condition.withLock { if fails { failing.insert(operation) } else { failing.remove(operation) } }
    }
    func hold(_ operation: Operation, afterwards: Bool = false) { condition.withLock { hold = (operation, afterwards) } }
    func release() { condition.withLock { released = true; condition.broadcast() } }
    @MainActor func reached() async {
        for _ in 0..<5000 where !condition.withLock({ held }) { try? await Task.sleep(for: .milliseconds(1)) }
        check(condition.withLock { held }, "The held file operation has not begun")
    }

    var storage: SettingsStore.Storage {
        let real = SettingsStore.Storage()
        return .init(read: { url in try self.run(.load) { try real.read(url) } },
                     write: { data, url in try self.run(.write) { try real.write(data, url) } },
                     imported: { url, coordinator in try self.run(.pick) { try real.imported(url, coordinator) } })
    }

    private func run<Value>(_ operation: Operation, _ work: () throws -> Value) throws -> Value {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let (hold, fails) = condition.withLock {
            precondition(!running, "Two file operations overlap")
            running = true
            counts[operation, default: 0] += 1
            defer { if self.hold?.operation == operation { self.hold = nil } }
            return (self.hold?.operation == operation ? self.hold : nil, failing.contains(operation))
        }
        defer { condition.withLock { running = false } }
        let error = CocoaError(operation == .write ? .fileWriteNoPermission : .fileReadNoPermission)
        if hold?.afterwards == false { wait() }
        if fails, hold?.afterwards != true { throw error }
        let result = try work()
        if hold?.afterwards == true { wait() }
        if fails { throw error }
        return result
    }
    private func wait() {
        condition.withLock {
            held = true
            while !released { precondition(condition.wait(until: Date() + 20), "A held file operation was not released") }
            held = false
            released = false
        }
    }
}

/// A folder of its own for one store, with the preferences of the versions before the JSON file.
@MainActor final class Fixture {
    let disk = Disk()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = "SettingsTests-" + UUID().uuidString
    let file: URL
    let defaults: UserDefaults

    init(_ saved: Data? = nil) throws {
        file = folder.appendingPathComponent("Socks5/settings.json")
        defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try saved?.write(to: file)
    }
    convenience init(_ saved: AppSettings) throws { try self.init(saved.encoded()) }

    func store() -> SettingsStore { SettingsStore(fileURL: file, legacy: defaults, storage: disk.storage) }
    func loaded() async -> SettingsStore {
        let store = store()
        await store.whenLoaded()
        return store
    }
    var bytes: Data { get throws { try Data(contentsOf: file) } }
    var saved: AppSettings { get throws { try AppSettings.decoded(bytes) } }
    var backups: [URL] {
        get throws {
            try FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".settings-") }
        }
    }
    /// A file as a person would choose it.
    func document(_ data: Data) throws -> URL {
        let url = folder.appendingPathComponent(UUID().uuidString + ".json")
        try data.write(to: url)
        return url
    }
    func document(_ settings: AppSettings) throws -> URL { try document(settings.encoded()) }

    func end(backups expected: Int = 0) throws {
        check(try backups.count == expected, "The copy of an import is still there")
        try FileManager.default.removeItem(at: folder)
        defaults.removePersistentDomain(forName: suite)
    }
}

extension SettingsStore {
    func whenLoaded() async { while loadState == .loading { try? await Task.sleep(for: .milliseconds(1)) } }
}

/// The description of the error that the operation must throw.
@MainActor func failure(_ operation: () async throws -> Void, file: StaticString = #file, line: UInt = #line) async -> String {
    do { try await operation() } catch { return error.localizedDescription }
    preconditionFailure("The operation succeeded", file: file, line: line)
}
