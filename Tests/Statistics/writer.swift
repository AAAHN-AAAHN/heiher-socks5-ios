import Foundation
import HevSocks5Server

/// The writer and the sampler of the app with the real counters of the engine.
@main struct WriterTests {
    static func record(_ writer: SocketIOWriter, _ ip: String, bytes: Int, sent: Bool) {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        precondition(inet_pton(AF_INET, ip, &address.sin_addr) == 1)
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                writer.record($0, length: socklen_t(MemoryLayout<sockaddr_in>.size), bytes: bytes, sent: sent)
            }
        }
    }

    static func main() {
        // The engine gives away a released writer without bytes again.
        let first = hev_socks5_server_io_writer_new()
        hev_socks5_server_io_writer_free(first)
        _ = SocketIOWriter()
        let last = hev_socks5_server_io_writer_new()
        precondition(last == first, "the writer is not released")
        hev_socks5_server_io_writer_free(last)

        var screen = TrafficStatisticsSampler()
        screen.sample()
        precondition(!screen.isOutdated && screen.total.received == 0 && screen.endpoints.rows.isEmpty)

        var writer = SocketIOWriter()
        let other = SocketIOWriter()!
        record(writer!, "192.0.2.44", bytes: 0, sent: true)
        record(writer!, "192.0.2.44", bytes: -1, sent: false)
        screen.sample()
        precondition(screen.total.received == 0 && screen.endpoints.rows.isEmpty, "only transferred bytes")
        record(writer!, "192.0.2.200", bytes: 17, sent: true)
        record(other, "192.0.2.7", bytes: 5, sent: false)
        record(writer!, "192.0.2.7", bytes: 23, sent: false)
        writer = nil
        screen.sample()
        precondition(!screen.isOutdated && screen.total.received == 17 && screen.total.sent == 28)
        precondition(screen.endpoints.rows.map(\.address) == ["192.0.2.200", "192.0.2.7"])
        precondition(screen.endpoints.rows.map(\.traffic.received) == [17, 0])
        precondition(screen.endpoints.rows.map(\.traffic.sent) == [0, 28])
        print("PASS writer")
    }
}
