import Foundation

/// The stored form, the validation limits and the exact text handed to the engine.
@main struct ConfigurationTests {
    static func main() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let stored = String(decoding: try encoder.encode(ServerSettings()), as: UTF8.self)
        precondition(stored == """
            {"authPassword":"","authUsername":"","bindIPv4Address":"0.0.0.0","bindIPv6Address":"::",\
            "bindInterface":"","listenAddress":"::","listenIPv6Only":false,"listenPort":"1080",\
            "udpListenAddress":"","udpListenPort":"1080","workers":"4"}
            """)
        let defaults = try ServerSettings().configuration()
        precondition(defaults == """
            main:
              workers: 4
              port: 1080
              listen-address: '::'
              udp-port: 1080
              udp-listen-address: ''
              listen-ipv6-only: false
              bind-address-v4: '0.0.0.0'
              bind-address-v6: '::'
              bind-interface: ''
            auth:
              username: ''
              password: ''
            """)
        var value = ServerSettings()
        value.workers = "64"; value.listenAddress = "0.0.0.0"; value.listenPort = "65535"
        value.udpListenAddress = "127.0.0.1"; value.udpListenPort = "0"; value.listenIPv6Only = true
        value.bindIPv4Address = "10.0.0.1"; value.bindIPv6Address = "fd00::1"; value.bindInterface = "en0"
        value.authUsername = "u'\\#{}: "; value.authPassword = "p''"
        let complete = try value.configuration()
        precondition(complete == """
            main:
              workers: 64
              port: 65535
              listen-address: '0.0.0.0'
              udp-port: 0
              udp-listen-address: '127.0.0.1'
              listen-ipv6-only: true
              bind-address-v4: '10.0.0.1'
              bind-address-v6: 'fd00::1'
              bind-interface: 'en0'
            auth:
              username: 'u''\\#{}: '
              password: 'p'''''
            """)
        print("PASS: stored defaults and generated YAML")

        for (path, valid, invalid) in [
            (\ServerSettings.workers, ["1", "64"], ["0", "65", "-1", "", "4x", " 4"]),
            (\ServerSettings.listenPort, ["1", "65535"], ["0", "65536", "-1", "", "1080 ", "99999"]),
            (\ServerSettings.udpListenPort, ["0", "65535"], ["65536", "-1", "", "1080-1090"])
        ] {
            for text in valid { var value = ServerSettings(); value[keyPath: path] = text; _ = try value.configuration() }
            for text in invalid {
                var value = ServerSettings(); value[keyPath: path] = text
                expect(value, "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535.")
            }
        }
        // The engine keeps seven characters of a port, so a number is written without a sign and leading zeros.
        for (workers, port) in [("+4", "+1080"), ("04", "0001080")] {
            var value = ServerSettings()
            value.workers = workers; value.listenPort = port; value.udpListenPort = port
            let written = try value.configuration()
            precondition(written == defaults, "A number is not written in its shortest form")
        }
        print("PASS: worker and port limits and the form of the numbers")

        let textRule = "Text fields must be one line of at most 255 UTF-8 bytes without control characters. Set both authentication fields or leave both empty."
        // One credential alone would otherwise start a server without the intended login.
        for path in [\ServerSettings.authUsername, \ServerSettings.authPassword] {
            var value = ServerSettings()
            value[keyPath: path] = "only"
            expect(value, textRule)
        }
        print("PASS: a username or a password alone is refused")

        // A combining mark after an apostrophe forms one Swift character with it.
        let apostrophes = ["\u{301}", "\u{FE0F}", "\u{20E3}", "\u{3099}", "'"].flatMap { ["'\($0)", "a'\($0)b", "''\($0)'"] }
        // Format characters are text: the joiner of an emoji, the non-joiner of a Persian word, a soft hyphen.
        let formatted = ["\u{1F468}\u{200D}\u{1F469}", "\u{645}\u{6CC}\u{200C}\u{62E}", "a\u{AD}b"]
        for text in apostrophes + formatted {
            var value = ServerSettings()
            value.authUsername = text; value.authPassword = text; value.bindInterface = text
            let lines = try value.configuration().split(separator: "\n")
            for key in ["username", "password", "bind-interface"] {
                let line = lines.first { $0.hasPrefix("  \(key): ") }!
                precondition(scalar(line.dropFirst(key.count + 4)).elementsEqual(text.utf8),
                             "\(key) does not carry its exact bytes")
            }
        }
        print("PASS: every apostrophe is escaped, also before combining marks, and format characters stay")

        let texts: [WritableKeyPath<ServerSettings, String>] = [
            \.listenAddress, \.udpListenAddress, \.bindIPv4Address, \.bindIPv6Address,
            \.bindInterface, \.authUsername, \.authPassword
        ]
        for path in texts {
            var value = ServerSettings()
            value.authUsername = "user"; value.authPassword = "password"
            value[keyPath: path] = String(repeating: "\u{ac00}", count: 85)
            _ = try value.configuration()
            value[keyPath: path] += "x"
            expect(value, textRule)
            for refused in ["\0", "\u{7}", "\t", "\n", "\r", "\u{7F}", "\u{85}", "\u{2028}", "\u{2029}"] {
                value[keyPath: path] = "a" + refused + "b"
                expect(value, textRule)
            }
            for excluded in ["\u{FFFE}", "\u{FFFF}"] {
                value[keyPath: path] = "a" + excluded + "b"
                expect(value, "Text fields must not contain U+FFFE or U+FFFF.")
            }
        }
        print("PASS: text fields are one line of at most 255 bytes without control characters")

        // Swift treats these pairs as equal; the engine and the stored file do not.
        for (composed, decomposed) in [("\u{e9}", "e\u{301}"), ("\u{ac00}", "\u{1100}\u{1161}")] {
            precondition(composed == decomposed)
            for path in texts + [\.workers, \.listenPort, \.udpListenPort] {
                var a = ServerSettings(), b = a
                a[keyPath: path] = composed; b[keyPath: path] = decomposed
                precondition(a != b && b != a && a == a && b == b)
                let copy = try JSONDecoder().decode(ServerSettings.self, from: encoder.encode(b))
                precondition(copy == b)
            }
        }
        var ipv6Only = ServerSettings()
        ipv6Only.listenIPv6Only = true
        precondition(ipv6Only != ServerSettings())
        print("PASS: settings are compared and stored byte for byte")
    }

    static func expect(_ value: ServerSettings, _ message: String) {
        do { _ = try value.configuration() } catch {
            precondition(error.localizedDescription == message, error.localizedDescription)
            return
        }
        preconditionFailure("An invalid configuration was accepted")
    }

    /// The bytes of one complete YAML single-quoted scalar.
    static func scalar(_ text: Substring) -> [UInt8] {
        var bytes = ArraySlice(Array(text.utf8)), result: [UInt8] = []
        let quote = UInt8(ascii: "'")
        precondition(bytes.popFirst() == quote)
        while let byte = bytes.popFirst() {
            if byte == quote {
                guard bytes.first == quote else {
                    precondition(bytes.isEmpty, "The scalar ends before the line does")
                    return result
                }
                bytes.removeFirst()
            }
            result.append(byte)
        }
        preconditionFailure("The scalar does not end")
    }
}
