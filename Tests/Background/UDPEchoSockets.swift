import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The kinds of this program's open sockets: 1 is TCP, 2 is UDP. The Unix socket of the system log is not its own.
func openSockets() -> [Int32] {
    // After the standard streams, which can be sockets too, a program gets the lowest free descriptors.
    (3..<Int32(64)).compactMap { descriptor in
        var kind: Int32 = 0, address = sockaddr()
        var kindLength = socklen_t(MemoryLayout<Int32>.size), addressLength = socklen_t(MemoryLayout<sockaddr>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &kind, &kindLength) == 0 else { return nil }
        getsockname(descriptor, &address, &addressLength)
        return address.sa_family == sa_family_t(AF_UNIX) ? nil : kind
    }
}
