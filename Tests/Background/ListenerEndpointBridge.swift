import Foundation
import Dispatch
import HevSocks5Server

/// The address that the app finds leads to a UDP association with its own server.
@main
struct ListenerEndpointBridge {
    static func main() {
        let cases = [
            ("127.0.0.1", false, false, "127.0.0.1"),
            ("0.0.0.0", false, false, "127.0.0.1"),
            ("::", false, false, "::1"),
            ("::", false, true, "127.0.0.1"),
            ("::", true, true, "::1"),
            ("::1", true, true, "::1")
        ]
        for (host, ipv6Only, preferIPv4, expected) in cases {
            precondition(Socks5ServerEndpoint.resolve(preferIPv4: preferIPv4) == nil)
            let configuration = """
            main:
              workers: 1
              port: 0
              udp-port: 0
              listen-address: '\(host)'
              listen-ipv6-only: \(ipv6Only)
            """
            let returned = DispatchGroup()
            returned.enter()
            DispatchQueue.global().async {
                let result = hev_socks5_server_main_from_str(configuration, UInt32(configuration.utf8.count))
                precondition(result == 0)
                returned.leave()
            }
            var address: Socks5UDPClient.Address?
            for _ in 0..<5000 {
                address = Socks5ServerEndpoint.resolve(preferIPv4: preferIPv4)
                if address != nil { break }
                usleep(1000)
            }
            precondition(address == Socks5UDPClient.Address(host: expected, port: address!.port) && address!.port != 0)
            associate(with: address!)
            hev_socks5_server_quit()
            precondition(Socks5ServerEndpoint.resolve(preferIPv4: preferIPv4) == nil)
            precondition(returned.wait(timeout: .now() + 5) == .success)
        }
        print("PASS: loopback address and port for each kind of listener, none after Stop")
    }

    private static func associate(with server: Socks5UDPClient.Address) {
        let queue = DispatchQueue(label: "echo.bridge"), ready = DispatchSemaphore(value: 0)
        let admission = Socks5UDPClient.Admission(), sockets = DispatchGroup()
        let client = Socks5UDPClient(queue: queue, admission: admission, generation: admission.begin(enabled: true),
                                     sockets: sockets, onEvent: { event in
            guard case .ready = event else { preconditionFailure("\(event)") }
            ready.signal()
        }, observe: { _, _, _ in })
        queue.sync { client.start(configuration: .init(server: server), now: DispatchTime.now().uptimeNanoseconds) }
        precondition(ready.wait(timeout: .now() + 5) == .success)
        queue.sync { client.stop() }
        precondition(sockets.wait(timeout: .now() + 5) == .success)
    }
}
