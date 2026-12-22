import Foundation
import HevSocks5Server

/// Takes the place of the system's uptime, the only clock of the speeds.
enum ProcessInfo {
    final class Clock { var systemUptime = 100.0 }
    nonisolated(unsafe) static let processInfo = Clock()
}

/// The native counters as a script. Rows come in any order, as from the engine.
private enum Native {
    nonisolated(unsafe) static var generation: UInt32 = 1
    nonisolated(unsafe) static var rows: [HevSocks5EndpointStats] = [row(0)]
    /// Which of the three reads of a sample finds a counter in an update.
    nonisolated(unsafe) static var rejected: Int?
    /// Happens between the size query and the copy of the rows.
    nonisolated(unsafe) static var beforeCopy: (() -> Void)?
    nonisolated(unsafe) static var reads = 0

    static func reject(_ read: Int) -> Bool {
        reads += 1
        return rejected == read
    }
}

private func row(_ id: UInt64, _ address: String = "Unattributed", order: UInt64 = 0,
                 received: UInt64 = 0, sent: UInt64 = 0) -> HevSocks5EndpointStats {
    var row = HevSocks5EndpointStats()
    row.id = id
    row.order = order
    row.received = received
    row.sent = sent
    withUnsafeMutableBytes(of: &row.address) { $0.copyBytes(from: address.utf8) }
    return row
}

@_cdecl("hev_socks5_server_endpoint_generation")
func scriptedGeneration() -> UInt32 { Native.generation }

@_cdecl("hev_socks5_server_endpoint_try_stats")
func scriptedStats(_ received: UnsafeMutablePointer<UInt64>, _ sent: UnsafeMutablePointer<UInt64>) -> Int32 {
    if Native.reject(1) { return -1 }
    received.pointee = Native.rows.reduce(0) { $0 + $1.received }
    sent.pointee = Native.rows.reduce(0) { $0 + $1.sent }
    return 0
}

@_cdecl("hev_socks5_server_endpoint_try_rows")
func scriptedRows(_ rows: UnsafeMutablePointer<HevSocks5EndpointStats>?, _ capacity: Int) -> Int {
    guard let rows else { return Native.reject(2) ? -1 : Native.rows.count }
    let change = Native.beforeCopy
    Native.beforeCopy = nil
    change?()
    for (index, row) in Native.rows.prefix(capacity).enumerated() { rows[index] = row }
    return Native.reject(3) ? -1 : Native.rows.count
}

private func check(_ condition: Bool, _ message: String, line: UInt = #line) {
    precondition(condition, message, line: line)
}

private extension TrafficStatisticsSampler {
    var addresses: [String] { endpoints.rows.map(\.address) }
    var volumes: [[UInt64]] { endpoints.rows.map { [$0.traffic.received, $0.traffic.sent] } }
    var speeds: [Double] { [total.sumRate] + endpoints.rows.map(\.traffic.sumRate) }
}

@main struct SamplerTests {
    @MainActor static func main() async {
        testOrder()
        testManyAddresses()
        testRejectedReadings()
        testAddressesDuringAReading()
        testVisits()
        testNewServerRuns()
        testDelay()
        await testCadence()
        print("PASS sampler")
    }

    /// Later addresses are appended whatever the order of IDs, rows and bytes is.
    private static func testOrder() {
        var screen = TrafficStatisticsSampler()
        screen.sample()
        check(screen.addresses.isEmpty && !screen.isOutdated, "no table without bytes")
        Native.rows = [row(9, "b", order: 5, received: 1), row(0), row(3, "a", order: 7, sent: 2)]
        screen.sample()
        check(screen.addresses == ["b", "a"], "order of appearance")
        check(screen.total.received == 1 && screen.total.sent == 2, "total")
        Native.rows = [row(4, "c", order: 9, sent: 3), row(3, "a", order: 7, sent: 2), row(0, received: 8),
                       row(9, "b", order: 5, received: 1)]
        screen.sample()
        check(screen.addresses == ["Unattributed", "b", "a", "c"], "appended")
        check(screen.volumes == [[8, 0], [1, 0], [0, 2], [0, 3]], "volumes")
        // The bytes of another worker were counted first but became visible later.
        Native.rows.append(row(5, "d", order: 6, sent: 4))
        screen.sample()
        check(screen.addresses == ["Unattributed", "b", "a", "c", "d"], "no table moves down")
    }

    /// Each address keeps its own values wherever its row is, and all of them have the time of one reading.
    private static func testManyAddresses() {
        Native.rows = [row(0)]
        var screen = TrafficStatisticsSampler()
        screen.sample()
        Native.rows += (1...512).map { row($0 * 3, "2001:db8::\($0)", order: 1000 - $0, received: $0) }
        screen.sample()
        check(screen.addresses == (1...512).reversed().map { "2001:db8::\($0)" }, "order of 512 addresses")
        for reading in 1...16 {
            let elapsed = Double(reading % 4 + 1) / 4
            ProcessInfo.processInfo.systemUptime += elapsed
            Native.rows.shuffle()
            for index in Native.rows.indices {
                Native.rows[index].received += Native.rows[index].id % 17
                Native.rows[index].sent += Native.rows[index].id % 31
            }
            screen.sample()
            for entry in screen.endpoints.rows {
                let native = Native.rows.first { $0.id == entry.id }!
                check(entry.traffic.received == native.received && entry.traffic.sent == native.sent, "volume")
                check(entry.traffic.receiveRate == Double(entry.id % 17) / elapsed &&
                      entry.traffic.sendRate == Double(entry.id % 31) / elapsed, "speed")
            }
            check(screen.total.received == Native.rows.reduce(0) { $0 + $1.received } &&
                  screen.total.sent == Native.rows.reduce(0) { $0 + $1.sent }, "total of 512 addresses")
        }
    }

    /// A reading that meets an update changes nothing but the note about it. The next one comes at its time.
    private static func testRejectedReadings() {
        Native.rows = [row(0), row(1, "a", order: 1, received: 10)]
        var screen = TrafficStatisticsSampler()
        screen.sample()
        Native.rows[1].received = 20
        for read in 1...3 {
            Native.rejected = read
            Native.reads = 0
            screen.sample()
            check(screen.isOutdated && screen.total.received == 10 && screen.volumes == [[10, 0]], "last values")
            check(Native.reads == read, "no other reading at once")
        }
        Native.rejected = nil
        screen.sample()
        check(!screen.isOutdated && screen.volumes == [[20, 0]] && screen.total.received == 20, "all values")
    }

    /// Addresses that appear during a reading do not disturb it and follow at the next one in their order, also
    /// if the first reading found only some of them. If they leave no room, only values that are there change.
    private static func testAddressesDuringAReading() {
        Native.rows = [row(0), row(1, "a", order: 1, received: 10)]
        var screen = TrafficStatisticsSampler()
        screen.sample()
        Native.rows[1].received = 20
        Native.beforeCopy = { Native.rows.insert(row(3, "c", order: 3, received: 5), at: 0) }
        screen.sample()
        check(!screen.isOutdated && screen.volumes == [[20, 0]] && screen.total.received == 20, "values at once")
        Native.rows.append(row(2, "b", order: 2, received: 7))
        screen.sample()
        check(!screen.isOutdated && screen.volumes == [[20, 0], [7, 0], [5, 0]], "b before c")
        check(screen.total.received == 32, "their bytes")

        func new(_ count: UInt64) -> [HevSocks5EndpointStats] {
            let known = UInt64(Native.rows.count)
            return (known..<known + count).map { row($0, "\($0)", order: $0, sent: 1) }
        }
        for resuming in [false, true] {
            // The row of c is the first one and has room. That of b is the last one, behind the new ones.
            let last = screen, more = new(5000)
            Native.rows[0].received += 100
            Native.rows[Native.rows.count - 1].received += 100
            Native.beforeCopy = { Native.rows.insert(contentsOf: more.reversed(), at: 1) }
            ProcessInfo.processInfo.systemUptime += 0.5
            screen.sample(resuming: resuming)
            check(screen.isOutdated && screen.addresses == last.addresses, "no new address without the others")
            check(screen.total.received == last.total.received + 200, "Total at once")
            check(screen.volumes[2][0] == last.volumes[2][0] + 100, "c at once")
            check(screen.speeds[3] == (resuming ? 0 : 200), "speed of c")
            check(screen.volumes[1] == last.volumes[1], "last value of b")
            ProcessInfo.processInfo.systemUptime += 0.5
            screen.sample()
            check(!screen.isOutdated && screen.addresses == last.addresses + more.map { "\($0.id)" }, "in their order")
            check(screen.volumes[1][0] == last.volumes[1][0] + 100, "new value of b")
            check(screen.speeds[2] == (resuming ? 0 : 100), "speed of b since its last value")
        }

        // A longer reading has room for more of them.
        let more = new(2000)
        Native.beforeCopy = { Native.rows += more }
        screen.sample()
        check(!screen.isOutdated, "room for 2,000")
    }

    /// Another visit shows the last values until its first reading and measures speeds from then on.
    private static func testVisits() {
        Native.rows = [row(0), row(1, "a", order: 1, received: 1000)]
        var screen = TrafficStatisticsSampler()
        screen.sample(resuming: true)
        check(screen.speeds == [0, 0], "no speed at first")
        Native.rows[1].received = 3000
        Native.rows[1].sent = 500
        ProcessInfo.processInfo.systemUptime += 0.625
        screen.sample()
        check(screen.speeds == [4000, 4000], "speed over the time between two readings")

        let last = screen
        Native.rows[1].received = 900_000
        for read in 1...3 {
            Native.rejected = read
            screen.sample(resuming: read == 1)
            check(screen.isOutdated && screen.volumes == last.volumes && screen.speeds == last.speeds, "last values")
        }
        Native.rejected = nil
        ProcessInfo.processInfo.systemUptime += 30
        screen.sample()
        check(!screen.isOutdated && screen.volumes == [[900_000, 500]] && screen.speeds == [0, 0], "volume at once")
        Native.rows[1].received += 50
        ProcessInfo.processInfo.systemUptime += 0.5
        screen.sample()
        check(screen.speeds == [100, 100], "speed of this visit")
    }

    /// Only a new server run removes values, even if its counters are higher or cannot be read yet.
    private static func testNewServerRuns() {
        Native.rows = [row(0), row(1, "a", order: 1, received: 10), row(2, "b", order: 2, received: 10)]
        var screen = TrafficStatisticsSampler()
        screen.sample()
        Native.generation += 1
        Native.rows = [row(2, "b", order: 3, received: 500), row(0), row(1, "a", order: 4, received: 600)]
        ProcessInfo.processInfo.systemUptime += 0.5
        screen.sample()
        check(screen.addresses == ["b", "a"] && screen.total.received == 1100 && screen.speeds == [0, 0, 0], "new run")
        Native.rows[0].sent = 50
        ProcessInfo.processInfo.systemUptime += 0.25
        screen.sample()
        check(screen.speeds == [200, 200, 0], "speed of the new run")

        Native.generation += 1
        Native.rows = [row(0)]
        Native.rejected = 1
        screen.sample()
        check(screen.isOutdated && screen.total.received == 0 && screen.addresses.isEmpty, "no value of the last run")
        Native.rejected = nil
        screen.sample()

        // A start between the reads: only the new run is shown.
        Native.rows = [row(0), row(1, "a", order: 5, received: 70)]
        Native.beforeCopy = {
            Native.generation += 1
            Native.rows = [row(0), row(3, "c", order: 6, received: 7)]
        }
        screen.sample()
        check(!screen.isOutdated && screen.total.received == 7 && screen.addresses == ["c"], "one run at a time")
    }

    private static func testDelay() {
        let modern = 813_628_800.0
        for (time, next) in [
            (100.125, 100.5), (100.5, 101), (101, 101.5), (101.25, 101.5), (101.5.nextDown, 101.5),
            (101.5.nextUp, 102), (102.0.nextDown, 102), (102.0.nextUp, 102.5), (0, 0.5), (-0.5, 0), (-0.75, -0.5),
            ((modern + 0.5).nextDown, modern + 0.5), ((modern + 0.5).nextUp, modern + 1),
            (modern.nextDown, modern), (modern.nextUp, modern + 0.5),
        ] {
            let delay = TrafficStatisticsSampler.delay(after: time)
            check(delay > 0 && delay <= 0.5 && time + delay == next, "boundary after \(time)")
        }
    }

    /// The first reading is immediate. The others start at the boundary that follows the reading before
    /// them, also after a long one, and none follows a cancellation.
    @MainActor private static func testCadence() async {
        final class Log {
            var starts: [Double] = []
            var ends: [Double] = []
            var resuming: [Bool] = []
        }
        let log = Log()
        func now() -> Double { Date().timeIntervalSinceReferenceDate }
        func start() -> Task<Void, Never> {
            Task { @MainActor in
                await TrafficStatisticsSampler.run {
                    log.starts.append(now())
                    log.resuming.append($0)
                    if log.starts.count == 3 { usleep(1_100_000) }
                    log.ends.append(now())
                }
            }
        }
        let cancelled = start()
        cancelled.cancel()
        await cancelled.value
        check(log.starts.isEmpty, "nothing after a cancellation")

        // Between two boundaries, where a fixed pause would always stay.
        let phase = now().truncatingRemainder(dividingBy: 0.5)
        try? await Task.sleep(for: .seconds(0.75 - phase))
        let task = start()
        // The main actor runs this next, before anything that the task waits for.
        await Task { @MainActor in check(log.starts.count == 1, "immediate") }.value
        while log.starts.count < 6 { try? await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        let count = log.starts.count
        await task.value
        check(log.starts.count == count, "nothing after a cancellation")
        check(log.resuming == [true] + Array(repeating: false, count: count - 1), "one first reading")
        let delays = zip(log.starts.dropFirst(), log.ends).map { start, end in
            start - ((end * 2).rounded(.down) + 1) / 2
        }
        check(delays.allSatisfy { $0 > -0.001 }, "not before the next boundary: \(delays)")
        check(delays.min()! < 0.2, "at a boundary, a fixed pause is 0.25 s late or more: \(delays)")
    }
}
