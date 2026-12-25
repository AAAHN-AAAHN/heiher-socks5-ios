import Foundation

/// Peer socket-I/O totals. Sampling never changes the native counters.
struct TrafficStatistics {
    private(set) var received: UInt64 = 0
    private(set) var sent: UInt64 = 0
    private(set) var receiveRate = 0.0
    private(set) var sendRate = 0.0
    private var sampledAt: TimeInterval?

    /// Sum before display rounding so small directional rates are not lost.
    var sumRate: Double { receiveRate + sendRate }

    mutating func sample(received: UInt64, sent: UInt64, at time: TimeInterval) {
        if let previous = sampledAt, time > previous,
           received >= self.received, sent >= self.sent {
            receiveRate = Double(received - self.received) / (time - previous)
            sendRate = Double(sent - self.sent) / (time - previous)
        } else {
            receiveRate = 0
            sendRate = 0
        }
        self.received = received
        self.sent = sent
        sampledAt = time
    }

    /// The next sample is the new base of the speeds, which are zero until the one after it.
    mutating func resetSpeedBase() {
        receiveRate = 0
        sendRate = 0
        sampledAt = nil
    }

    static func capacity(_ bytes: Double) -> String {
        scaled(bytes, units: ["KB", "MB", "GB", "TB", "PB"])
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        scaled(bytesPerSecond * 8, units: ["Kbps", "Mbps", "Gbps", "Tbps", "Pbps"])
    }

    private static func scaled(_ amount: Double, units: [String]) -> String {
        var index = 0
        var divisor = 1_000.0
        while index + 1 < units.count && amount >= divisor * 1_000 {
            index += 1
            divisor *= 1_000
        }
        // Round the numeric value in the selected SI unit, then display exactly
        // two decimals. Keep raw counters/rates intact for subsequent samples.
        let rounded = (amount / (divisor / 100)).rounded(.toNearestOrAwayFromZero) / 100
        return String(format: "%.2f %@", locale: Locale(identifier: "en_US_POSIX"), rounded, units[index])
    }
}

/// One entry per peer IP. An address that appears later is appended.
struct EndpointTrafficStatistics {
    struct Entry: Identifiable {
        let id: UInt64
        let address: String
        var traffic = TrafficStatistics()
    }

    private var entries: [Entry] = []
    private var positions: [UInt64: Int] = [:]

    /// Bytes of unknown peers have the ID 0 and are shown only if there are any.
    var rows: [Entry] {
        entries.filter { $0.id != 0 || $0.traffic.received != 0 || $0.traffic.sent != 0 }
    }

    func contains(id: UInt64) -> Bool { positions[id] != nil }

    mutating func sample(id: UInt64, address: @autoclosure () -> String, received: UInt64,
                         sent: UInt64, at time: TimeInterval) {
        let position = positions[id, default: entries.count]
        if position == entries.count {
            positions[id] = position
            entries.append(Entry(id: id, address: address()))
        }
        entries[position].traffic.sample(received: received, sent: sent, at: time)
    }

    mutating func resetSpeedBase() {
        for position in entries.indices { entries[position].traffic.resetSpeedBase() }
    }
}
