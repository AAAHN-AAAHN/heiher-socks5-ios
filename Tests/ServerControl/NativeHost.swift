import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The actual controller and engine, driven by lines of JSON. One line holds the intents of one
/// main-actor turn. A pause within it keeps a finished engine call from being delivered.
@main struct NativeHost {
    struct Intent: Decodable {
        let settings: ServerSettings
        let running: Bool, start: Bool
        let pause: UInt32
    }

    @MainActor static func main() async throws {
        let server = ServerController()
        while let line = await Task.detached(operation: { readLine() }).value {
            let intents = try JSONDecoder().decode([Intent].self, from: Data(line.utf8))
            for intent in intents {
                server.apply(intent.settings, running: intent.running, start: intent.start)
                usleep(intent.pause * 1000)
            }
            var state: [String: Any] = ["running": server.isRunning, "status": server.status]
            state["configuration"] = try? intents.last?.settings.configuration()
            state["descriptors"] = (0..<4096).filter { fcntl($0, F_GETFD) >= 0 }.count
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: state) + Data("\n".utf8))
        }
        server.apply(ServerSettings(), running: false)
        while server.isRunning { try await Task.sleep(for: .milliseconds(2)) }
    }
}
