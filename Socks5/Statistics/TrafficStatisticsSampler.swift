import Foundation
import HevSocks5Server

/// What the Statistics screen shows. A reading replaces all of it at once.
struct TrafficStatisticsSampler {
    private(set) var total = TrafficStatistics()
    private(set) var endpoints = EndpointTrafficStatistics()
    /// The server was just updating a counter, so the values are those of an earlier reading.
    private(set) var isOutdated = false
    private var generation: UInt32?
    private var isResuming = true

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
        isResuming = isResuming || resuming
        guard let reading = Self.read() else {
            isOutdated = true
            return
        }
        guard generation == hev_socks5_server_endpoint_generation() else { return sample() }
        let time = ProcessInfo.processInfo.systemUptime
        if isResuming {
            total = TrafficStatistics()
            endpoints = EndpointTrafficStatistics()
        }
        total.sample(received: reading.received, sent: reading.sent, at: time)
        for var row in reading.rows {
            endpoints.sample(id: row.id, address: withUnsafeBytes(of: &row.address) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }, received: row.received, sent: row.sent, at: time)
        }
        isOutdated = false
        isResuming = false
    }

    /// The rows are in the order in which their addresses appeared in this server run.
    private static func read() -> (received: UInt64, sent: UInt64, rows: [HevSocks5EndpointStats])? {
        var received: UInt64 = 0
        var sent: UInt64 = 0
        guard hev_socks5_server_endpoint_try_stats(&received, &sent) == 0 else { return nil }
        let capacity = hev_socks5_server_endpoint_try_rows(nil, 0)
        guard capacity > 0 else { return nil }
        var rows = [HevSocks5EndpointStats](repeating: HevSocks5EndpointStats(), count: capacity)
        // An address that appeared meanwhile leaves no room for all rows.
        guard hev_socks5_server_endpoint_try_rows(&rows, capacity) == capacity else { return nil }
        return (received, sent, rows.sorted { $0.order < $1.order })
    }
}
