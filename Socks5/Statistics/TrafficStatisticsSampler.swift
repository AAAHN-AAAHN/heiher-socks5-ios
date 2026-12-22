import Foundation
import HevSocks5Server

/// What the Statistics screen shows. A reading replaces all of it at once.
struct TrafficStatisticsSampler {
    private(set) var total = TrafficStatistics()
    private(set) var endpoints = EndpointTrafficStatistics()
    /// The last reading was rejected or had no room for all rows, so values or new addresses are missing.
    private(set) var isOutdated = false
    private var generation: UInt32?

    /// Samples at once and then at each .0 and .5 second of the device clock until the task is cancelled.
    /// A boundary that passes meanwhile is left out.
    @MainActor static func run(_ sample: (_ resuming: Bool) -> Void) async {
        var resuming = true
        while !Task.isCancelled {
            sample(resuming)
            resuming = false
            try? await Task.sleep(for: .seconds(delay(after: Date().timeIntervalSinceReferenceDate)))
        }
    }

    static func delay(after time: TimeInterval) -> TimeInterval {
        ((time * 2).rounded(.down) + 1) / 2 - time
    }

    /// The first reading of another visit is the new base of all speeds. The last values stay until then.
    mutating func sample(resuming: Bool = false) {
        let generation = hev_socks5_server_endpoint_generation()
        if generation != self.generation {
            // The server has started again with new counters.
            self = TrafficStatisticsSampler()
            self.generation = generation
        }
        if resuming {
            total.resetSpeedBase()
            endpoints.resetSpeedBase()
        }
        guard let reading = Self.read() else {
            isOutdated = true
            return
        }
        guard generation == hev_socks5_server_endpoint_generation() else { return sample() }
        let time = ProcessInfo.processInfo.systemUptime
        total.sample(received: reading.received, sent: reading.sent, at: time)
        // Without room for all rows an earlier address can be missing, so no new one is added.
        for var row in reading.rows where reading.isComplete || endpoints.contains(id: row.id) {
            endpoints.sample(id: row.id, address: withUnsafeBytes(of: &row.address) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }, received: row.received, sent: row.sent, at: time)
        }
        isOutdated = !reading.isComplete
    }

    /// The rows are in the order in which their addresses appeared in this server run.
    private static func read() -> (received: UInt64, sent: UInt64, rows: ArraySlice<HevSocks5EndpointStats>,
                                   isComplete: Bool)? {
        var received: UInt64 = 0
        var sent: UInt64 = 0
        guard hev_socks5_server_endpoint_try_stats(&received, &sent) == 0 else { return nil }
        let known = hev_socks5_server_endpoint_try_rows(nil, 0)
        guard known > 0 else { return nil }
        // The spare rows are for addresses that appear before the copy, which takes longer with more rows.
        var rows = [HevSocks5EndpointStats](repeating: HevSocks5EndpointStats(), count: known + max(1024, known / 4))
        let count = hev_socks5_server_endpoint_try_rows(&rows, rows.count)
        guard count > 0 else { return nil }
        let isComplete = count <= rows.count
        rows.removeLast(max(rows.count - count, 0))
        rows.sort { $0.order < $1.order }
        // The copy can miss an address that appears meanwhile and yet have a later one. Both wait for the next reading.
        return (received, sent, rows.prefix(known), isComplete)
    }
}
