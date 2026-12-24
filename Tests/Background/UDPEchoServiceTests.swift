import Foundation
#if canImport(Combine)
import Combine
#endif

/// Each datagram needs a permit after the system has accepted it. The one that
/// waits for its permit holds the service at that moment.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock(), permits = DispatchSemaphore(value: 0)
    private var accepted = 0
    var sent: Int { lock.lock(); defer { lock.unlock() }; return accepted }

    func pass() {
        lock.lock()
        accepted += 1
        lock.unlock()
        permits.wait()
    }

    func permit(_ count: Int) { for _ in 0..<count { permits.signal() } }
}

/// The argument is the port of a SOCKS5 server on 127.0.0.1 that needs no credentials.
@main
struct UDPEchoServiceTests {
    static func main() async throws {
        addresses()
        try parser()
        try await storage()
        try await model()
        try await counter(server: .init(host: "127.0.0.1", port: UInt16(CommandLine.arguments[1])!)!)
        print("PASS: UDP Echo addresses, input, storage, model and counter")
    }

    static func addresses() {
        let v4 = Socks5UDPClient.Address(host: "127.0.0.1", port: 7)!
        let mapped = Socks5UDPClient.Address(host: "::ffff:127.0.0.1", port: 7)!
        precondition(v4 == mapped && v4.host == "127.0.0.1" && Set([v4, mapped]).count == 1)
        precondition(Socks5UDPClient.Address(host: "127.0.0.1\u{0}garbage", port: 7) == nil)
        precondition(Socks5UDPClient.Address(host: "fe80::1%1", port: 7) == nil)
        precondition(Socks5UDPClient.Address(host: "fe80::1%1", port: 7, allowScope: true)!.scope == 1)
        precondition(Socks5UDPClient.Address(host: "fe80::1", port: 7)!.requiresScope)
        precondition(Socks5UDPClient.Address(host: "ff02::1", port: 7)!.requiresScope)
        precondition(!Socks5UDPClient.Address(host: "fd00::1", port: 7)!.requiresScope)
        precondition(Socks5UDPClient.Credentials(username: "\u{e9}", password: "p") !=
                     Socks5UDPClient.Credentials(username: "e\u{301}", password: "p"))
    }

    static func parser() throws {
        let input = PeriodicUDPEchoSettings(enabled: true,
            destinations: " 1.2.3.4,::ffff:1.2.3.4\r\n::1\u{2028}2001:db8::1 ", period: " 7 ")
        let plan = try PeriodicUDPEchoService.parse(input)
        precondition(plan.interval == 7_000_000)
        precondition(plan.targets[0].map(\.host) == ["1.2.3.4"])
        precondition(plan.targets[1].map(\.host) == ["::1", "2001:db8::1"])
        precondition(plan.targets.flatMap { $0 }.allSatisfy { $0.port == 7 })
        for host in ["", "example.com", "127.0.0.1:7", "fe80::1%lo", "fe80::1", "1.1.1.1\u{0}"] {
            do {
                _ = try PeriodicUDPEchoService.parse(.init(enabled: true, destinations: host, period: "1"))
                preconditionFailure("Invalid address accepted")
            } catch PeriodicUDPEchoService.InputError.invalid {}
        }
        for period in ["", "0", "-1", "+1", "0.5", "NaN", "18446744073709551615"] {
            do {
                _ = try PeriodicUDPEchoService.parse(.init(enabled: true, destinations: "::1", period: period))
                preconditionFailure("Invalid period accepted")
            } catch PeriodicUDPEchoService.InputError.invalid {}
        }
        let many = (0..<65_536).map { "10.\($0 >> 8).\($0 & 255).1" }.joined(separator: ",")
        let maximum = try PeriodicUDPEchoService.parse(.init(enabled: true, destinations: many, period: "1"))
        precondition(maximum.targets[0].count == 65_536)
        do {
            _ = try PeriodicUDPEchoService.parse(.init(enabled: true, destinations: many + ",11.0.0.1", period: "1"))
            preconditionFailure("Unique target limit not enforced")
        } catch PeriodicUDPEchoService.InputError.invalid {}
        let duplicate = String(repeating: "1.1.1.1,\n", count: 100_000)
        let repeated = try PeriodicUDPEchoService.parse(.init(enabled: true, destinations: duplicate, period: "1"))
        precondition(repeated.targets[0].count == 1)
        let longPeriod = String(repeating: "0", count: 250_000) + "1"
        let longValue = try PeriodicUDPEchoService.parse(.init(enabled: true, period: longPeriod))
        precondition(longValue.interval == 1_000_000)
        var checks = 0
        do {
            _ = try PeriodicUDPEchoService.parse(.init(enabled: true, period: longPeriod), isCurrent: {
                checks += 1
                return checks < 3
            })
            preconditionFailure("Long period parsing ignored cancellation")
        } catch PeriodicUDPEchoService.InputError.cancelled {}
        do {
            _ = try PeriodicUDPEchoService.parse(.init(enabled: true, destinations: many, period: "1"),
                                                isCurrent: { false })
            preconditionFailure("Cancelled parsing continued")
        } catch PeriodicUDPEchoService.InputError.cancelled {}
        let a = PeriodicUDPEchoSettings(destinations: "\u{e9}")
        let b = PeriodicUDPEchoSettings(destinations: "e\u{301}")
        precondition(a != b)
    }

    static func load(_ store: PeriodicUDPEchoStore) async -> Result<PeriodicUDPEchoSettings?, Error> {
        await withCheckedContinuation { continuation in store.load { continuation.resume(returning: $0) } }
    }

    static func save(_ value: PeriodicUDPEchoSettings, to store: PeriodicUDPEchoStore) async throws {
        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            store.save(value) { continuation.resume(returning: $0) }
        }
        try result.get()
    }

    static func storage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("periodic-udp-echo.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PeriodicUDPEchoStore(url: url)
        let missing = try await load(store).get()
        precondition(missing == nil)
        let value = PeriodicUDPEchoSettings(enabled: false,
            destinations: String(repeating: "1.1.1.1,\r\n", count: 20_000) + "e\u{301}", period: "")
        try await save(value, to: store)
        let restored = try await load(store).get()
        precondition(restored == value)
        let data = try Data(contentsOf: url)
        precondition(data.count > 65_536)
        for invalid in ["null", "{}", #"{"enabled":null,"destinations":"","period":"1"}"#,
                        #"{"enabled":false,"destinations":7,"period":"1"}"#] {
            try Data(invalid.utf8).write(to: url, options: .atomic)
            if case .success = await load(store) { preconditionFailure("Malformed settings accepted") }
        }
        let delayed = DispatchQueue(label: "echo.store.delayed")
        delayed.suspend()
        let coalesced = PeriodicUDPEchoStore(url: url, queue: delayed)
        for index in 0..<100 {
            coalesced.save(.init(period: String(index))) { _ in preconditionFailure("Superseded save executed") }
        }
        let final = PeriodicUDPEchoSettings(period: "12345")
        let completion: Result<Void, Error> = await withCheckedContinuation { continuation in
            coalesced.save(final) { continuation.resume(returning: $0) }
            delayed.resume()
        }
        try completion.get()
        let latest = try await load(coalesced).get()
        precondition(latest == final)
    }

    @MainActor
    static func wait(line: UInt = #line, until condition: () -> Bool) async throws {
        let deadline = DispatchTime.now() + 5
        while !condition() {
            precondition(DispatchTime.now() < deadline, "Condition not reached", line: line)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @MainActor
    static func model() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("periodic-udp-echo.json")
        let stored = PeriodicUDPEchoSettings(destinations: "192.0.2.1", period: "700")
        let data = try JSONEncoder().encode(stored)

        // Until the stored settings are known an edit would replace them with defaults.
        try data.write(to: url)
        let queue = DispatchQueue(label: "echo.model.delayed-load")
        queue.suspend()
        let model = PeriodicUDPEchoModel(store: PeriodicUDPEchoStore(url: url, queue: queue))
        model.setEnabled(true)
        model.setPeriod("5")
        precondition(!model.isLoaded && !model.enabled)
        queue.resume()
        try await wait { model.isLoaded }
        precondition(model.settings == stored)
        model.setPeriod("800")
        model.setDestinations("2001:db8::1,\r\n1.1.1.1")
        let edited = PeriodicUDPEchoSettings(destinations: "2001:db8::1,\r\n1.1.1.1", period: "800")
        try await wait {
            (try? JSONDecoder().decode(PeriodicUDPEchoSettings.self, from: Data(contentsOf: url))) == edited
        }
        precondition(model.storageError == nil)

        // Settings that cannot be read, here because of a folder in their place, stay as they are.
        // Retry takes them once it can.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let failed = PeriodicUDPEchoModel(store: PeriodicUDPEchoStore(url: url))
        try await wait { failed.storageError != nil }
        failed.setEnabled(true)
        failed.setDestinations("1.1.1.1")
        failed.retryStorage()
        precondition(failed.storageError == nil)
        try await wait { failed.storageError != nil }
        precondition(!failed.isLoaded && !failed.enabled)
        try FileManager.default.removeItem(at: url)
        try data.write(to: url)
        failed.retryStorage()
        try await wait { failed.isLoaded }
        precondition(failed.settings == stored && failed.storageError == nil)

        // Damaged settings are lost. The defaults can be used, and an edit or Retry replaces the file.
        for edit in ["2000", nil] {
            try Data("{\"enabled\":".utf8).write(to: url)
            let damaged = PeriodicUDPEchoModel(store: PeriodicUDPEchoStore(url: url))
            try await wait { damaged.storageError != nil }
            precondition(damaged.isLoaded && damaged.settings == PeriodicUDPEchoSettings())
            if let edit { damaged.setPeriod(edit) } else { damaged.retryStorage() }
            let replaced = PeriodicUDPEchoSettings(period: edit ?? "1000")
            try await wait {
                (try? JSONDecoder().decode(PeriodicUDPEchoSettings.self, from: Data(contentsOf: url))) == replaced
            }
            try await wait { damaged.storageError == nil }
        }

        // A failed save keeps the edit. Retry stores it.
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)
        failed.setPeriod("900")
        try await wait { failed.storageError != nil }
        precondition(failed.period == "900" && failed.isLoaded)
        try FileManager.default.removeItem(at: directory)
        failed.retryStorage()
        try await wait { FileManager.default.fileExists(atPath: url.path) }
        let saved = try JSONDecoder().decode(PeriodicUDPEchoSettings.self, from: Data(contentsOf: url))
        precondition(saved == failed.settings && failed.storageError == nil)

        // With an owner that stores the settings, each edit reaches it and restore does not.
        var calls = [PeriodicUDPEchoSettings]()
        var reentrant: PeriodicUDPEchoModel!
        reentrant = PeriodicUDPEchoModel(store: nil, save: { value in
            calls.append(value)
            if value.enabled { reentrant.setEnabled(false) }
        })
        reentrant.setEnabled(true)
        precondition(!reentrant.enabled && reentrant.state == "Off")
        precondition(calls.count == 2 && calls[0].enabled && !calls[1].enabled)
        reentrant.restore(.init(destinations: "", period: ""))
        precondition(reentrant.destinations.isEmpty && reentrant.period.isEmpty && calls.count == 2)
    }

    /// The count belongs to one On: it survives edits and new servers, ends exact and starts at zero.
    @MainActor
    static func counter(server: Socks5UDPClient.Address) async throws {
        let gate = Gate()
        let model = PeriodicUDPEchoModel(store: nil, prepareObserver: {
            { _, count, sent in if sent && count == 11 { gate.pass() } }
        })
        defer { gate.permit(1000) }
        var isNew = false, showedOldCount = false
        func published() { if isNew && model.sentCount != 0 { showedOldCount = true } }
        #if canImport(Combine)
        let subscription = model.objectWillChange.sink { published() }
        defer { subscription.cancel() }
        #else
        model.objectWillChange.receive = published
        #endif
        func startServer() { model.setServer(resolve: { .init(server: server) }, runID: UUID()) }

        model.setDestinations("127.0.0.1")
        model.setPeriod("20")
        startServer()
        model.setEnabled(true)
        gate.permit(5)
        try await wait { gate.sent == 6 }
        // The sixth datagram is on its way while Off is chosen, so it counts.
        model.setEnabled(false)
        gate.permit(1)
        try await wait { model.state == "Off" && model.sentCount == 6 }

        model.setEnabled(true)
        precondition(model.sentCount == 0)
        gate.permit(5)
        try await wait { gate.sent == 12 }
        startServer()
        model.setPeriod("25")
        gate.permit(6)
        try await wait { gate.sent == 18 }
        model.setDestinations("invalid.example")
        gate.permit(1)
        try await wait { model.state.contains("Enter numeric IPv4") && model.sentCount == 12 }

        model.setDestinations("127.0.0.1")
        gate.permit(5)
        // Blocks this actor, so the publications of these datagrams are still queued below.
        while gate.sent < 24 { usleep(1000) }
        model.setEnabled(false)
        model.setEnabled(true)
        model.setServer(resolve: nil, runID: nil)
        precondition(model.sentCount == 0)
        isNew = true
        gate.permit(1)
        try await wait { model.state == "Waiting for SOCKS5 server" }
        try await Task.sleep(for: .milliseconds(600))
        precondition(!showedOldCount && model.sentCount == 0 && gate.sent == 24)

        // An input that cannot be used sends nothing, and an edit while Off keeps the last count.
        isNew = false
        gate.permit(2)
        startServer()
        try await wait { gate.sent == 27 }
        model.setEnabled(false)
        gate.permit(1)
        try await wait { model.state == "Off" && model.sentCount == 3 }
        model.setDestinations("invalid.example")
        precondition(model.sentCount == 3)
        model.setEnabled(true)
        try await wait { model.state.contains("Enter numeric IPv4") }
        precondition(model.sentCount == 0 && gate.sent == 27)
    }
}
