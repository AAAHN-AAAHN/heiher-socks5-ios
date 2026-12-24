import Foundation

/// The actual app on UIHost with the actual engine, driven by lines of JSON. The end of the input
/// ends the process with its server at once, as the system ends an app.
@main struct SettingsHost {
    struct Action: Decodable {
        var press, field, text, file: String?
    }

    @MainActor static func main() async throws {
        let window = AppWindow(AppProcess(Socks5App()))
        while let line = await Task.detached(operation: { readLine() }).value {
            for action in try JSONDecoder().decode([Action].self, from: Data(line.utf8)) {
                if let name = action.press { await window.press(name) }
                if let name = action.field { window.field(name).text.wrappedValue = action.text! }
                if let path = action.file { await window.pick(.success(URL(fileURLWithPath: path))) }
            }
            FileHandle.standardOutput.write(try JSONEncoder().encode(window.texts) + Data("\n".utf8))
        }
    }
}
