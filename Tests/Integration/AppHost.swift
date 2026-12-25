import Foundation
import HevSocks5Server

/// The complete app on UIHost with the engine it is linked with. Audio and location are doubles. Each line of the
/// input is a list of actions; the answer is what a person sees and can use, what the services do and what the engine
/// has counted. The end of the input ends the process with its server at once, as the system ends an app.
@main struct AppHost {
    struct Action: Decodable {
        /// The name of a button or tab, of a switch with its new state, a chosen file.
        var press, toggle, file, window: String?
        var on: Bool?
    }
    struct Answer: Encodable {
        var texts: [String] = [], values: [String: String] = [:]
        /// The titles of the enabled buttons and switches.
        var usable: [String] = []
        /// The number of fields that accept text.
        var fields = 0
        var audio = false, location = false, sampling = false
        /// Bytes toward and from each peer address.
        var peers: [String: [UInt64]] = [:]
    }

    @MainActor static func main() async throws {
        let sound = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("Silence.wav")
        AudioSim.shared.use { $0.asset = sound }
        CLLocationManager.authorization = .authorizedWhenInUse
        UIApplication.shared.applicationState = .inactive
        let process = AppProcess(Socks5App())
        var window: AppWindow? = AppWindow(process)
        while let line = await Task.detached(operation: { readLine() }).value {
            for action in try JSONDecoder().decode([Action].self, from: Data(line.utf8)) {
                if let name = action.press { await window!.press(name) }
                if let name = action.toggle { choose(name, action.on!, in: window!, of: process.app) }
                if let path = action.file { await window!.pick(.success(URL(fileURLWithPath: path))) }
                switch action.window {
                case "discard": AppWindow.current = nil; window = nil
                case "open": window = AppWindow(process)
                case "active":
                    UIApplication.shared.applicationState = .active
                    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
                    await window!.enter(.active)
                case "background":
                    UIApplication.shared.applicationState = .background
                    await window!.enter(.background)
                case "located":
                    let manager = CLLocationManager.instances.last { $0.starts > $0.stops }!
                    manager.delegate!.locationManager(manager, didUpdateLocations: [CLLocation()])
                default: break
                }
            }
            await Task.yield()
            FileHandle.standardOutput.write(try JSONEncoder().encode(answer(window)) + Data("\n".utf8))
        }
    }

    /// Uses a switch. Audio and location must know the choice before the settings change, so that saving never holds it up.
    @MainActor private static func choose(_ name: String, _ on: Bool, in window: AppWindow, of app: any App) {
        let owned = Mirror(reflecting: app).children.map(\.value)
        let settings = owned.compactMap { $0 as? StateObject<SettingsStore> }.first!.wrappedValue
        let services = owned.compactMap { $0 as? StateObject<BackgroundKeepAlive> }.first!.wrappedValue
        let service = ["Loop silent WAV": \BackgroundKeepAlive.audioEnabled, "Continuous location": \.locationEnabled][name]
        let changes = settings.objectWillChange.sink { _ in
            MainActor.assumeIsolated {
                if let service { precondition(services[keyPath: service] == on, "The settings had \(name) before its service") }
            }
        }
        window.toggle(name)!.wrappedValue = on
        changes.cancel()
    }

    @MainActor private static func answer(_ window: AppWindow?) -> Answer {
        var answer = Answer(texts: window?.texts ?? [], values: window?.values ?? [:],
                            audio: AudioSim.shared.use { $0.playing },
                            location: CLLocationManager.instances.contains { $0.starts > $0.stops },
                            sampling: AppWindow.tasks > 0)
        window?.visit { node, enabled in
            if enabled, node.element is FieldElement { answer.fields += 1 }
            guard enabled, node.element is ButtonElement || node.element is ToggleElement else { return }
            answer.usable += node.texts
        }
        var rows = [HevSocks5EndpointStats](repeating: .init(), count: 32)
        while true {
            // The engine refuses a reading while it updates a counter.
            let count = hev_socks5_server_endpoint_try_rows(&rows, rows.count)
            guard count < 0 else { rows.removeLast(rows.count - count); break }
        }
        for var row in rows {
            let address = withUnsafeBytes(of: &row.address) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            answer.peers[address] = [row.received, row.sent]
        }
        return answer
    }
}
