import Foundation

/// The JSON document: what it contains, what it refuses and what it keeps byte for byte.
@main struct SettingsTests {
    static func main() throws {
        try values()
        try refusedDocuments()
        try echo()
        try size()
    }

    static func object(_ settings: AppSettings) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: settings.encoded()) as! [String: Any]
    }

    static func decoded(_ object: Any) throws -> AppSettings {
        try AppSettings.decoded(JSONSerialization.data(withJSONObject: object))
    }

    static func refuse(_ data: Data, _ what: String) {
        precondition((try? AppSettings.decoded(data)) == nil, "Accepted: \(what)")
    }

    static func values() throws {
        let defaults = AppSettings()
        precondition(defaults.server == ServerSettings() && !defaults.serverRunning && defaults.selectedTab == .statistics)
        precondition(!defaults.background.continuousLocation && !defaults.background.silentAudio)
        check(try object(defaults).keys.sorted() == ["background", "selectedTab", "server", "serverRunning", "version"])

        var settings = defaults
        let texts: [(WritableKeyPath<ServerSettings, String>, String)] = [
            (\.workers, "2"), (\.listenAddress, "127.0.0.1"), (\.listenPort, "9876"), (\.udpListenAddress, "::1"),
            (\.udpListenPort, "0"), (\.bindIPv4Address, "127.0.0.2"), (\.bindIPv6Address, "::1"), (\.bindInterface, "en0"),
            (\.authUsername, "user'\u{ac00}"), (\.authPassword, "pass' #\"\\\u{1100}\u{1161}")]
        for (path, text) in texts { settings.server[keyPath: path] = text }
        settings.server.listenIPv6Only = true
        settings.serverRunning = true
        settings.background.continuousLocation = true
        settings.background.silentAudio = true
        for tab in [AppSettings.Tab.statistics, .server, .background, .settings] {
            settings.selectedTab = tab
            let copy = try AppSettings.decoded(settings.encoded())
            precondition(copy == settings && copy.selectedTab == tab)
            for (path, text) in texts { precondition(copy.server[keyPath: path].utf8.elementsEqual(text.utf8)) }
        }
        settings.server.listenPort = ""
        check(try AppSettings.decoded(settings.encoded()) == settings, "An unfinished text was replaced")
        print("PASS: every value, the running state and each tab survive the JSON document byte for byte")
    }

    static func refusedDocuments() throws {
        let document = try object(AppSettings())
        for key in ["version", "server", "serverRunning", "background", "selectedTab"] {
            var changed = document
            changed[key] = nil
            refuse(try JSONSerialization.data(withJSONObject: changed), "a document without \(key)")
            changed[key] = NSNull()
            refuse(try JSONSerialization.data(withJSONObject: changed), "null for \(key)")
        }
        for (key, value) in [("version", 0), ("version", 2), ("version", -1), ("version", Int.max),
                             ("selectedTab", "future"), ("serverRunning", "true")] as [(String, Any)] {
            var changed = document
            changed[key] = value
            refuse(try JSONSerialization.data(withJSONObject: changed), "\(value) for \(key)")
        }
        for group in ["server", "background"] {
            let fields = document[group] as! [String: Any]
            for key in fields.keys where key != "periodicUDPEcho" {
                for value in [nil, NSNull(), 1] as [Any?] {
                    var changed = document, other = fields
                    other[key] = value
                    changed[group] = other
                    refuse(try JSONSerialization.data(withJSONObject: changed), "\(value ?? "nothing") for \(group).\(key)")
                }
            }
        }
        let valid = try AppSettings().encoded()
        for text in ["", "{", "{}", "[]", "null", "true", "not JSON"] { refuse(Data(text.utf8), "'\(text)'") }
        refuse(valid + Data("x".utf8), "text after the document")
        var future = document
        future["unknown"] = ["ignored": true]
        check(try decoded(future) == AppSettings())
        print("PASS: incomplete, malformed and future documents are refused as a whole; unknown keys are ignored")
    }

    static func echo() throws {
        var settings = AppSettings()
        let defaults = settings.background.periodicUDPEcho
        precondition(!defaults.enabled && defaults.destinations == "1.1.1.1" && defaults.period == "1000")
        func document(_ change: (inout [String: Any]) -> Void) throws -> Data {
            var document = try object(AppSettings())
            var background = document["background"] as! [String: Any]
            change(&background)
            document["background"] = background
            return try JSONSerialization.data(withJSONObject: document)
        }
        let old = try document {
            $0["periodicUDPEcho"] = nil
            $0["periodicPing"] = ["enabled": true, "destinations": "127.0.0.2", "period": "1"]
        }
        check(try AppSettings.decoded(old).background.periodicUDPEcho == defaults)
        for value in [NSNull(), true, [], [:], ["enabled": false, "destinations": "1.1.1.1"],
                      ["enabled": "true", "destinations": "", "period": "1000"],
                      ["enabled": false, "destinations": NSNull(), "period": "1000"]] as [Any] {
            refuse(try document { $0["periodicUDPEcho"] = value }, "\(value) for Echo")
        }
        for echo in [AppSettings.Background.UDPEcho(enabled: true, destinations: "", period: ""),
                     .init(enabled: false, destinations: "192.0.2.1,\n192.0.2", period: "0")] {
            settings.background.periodicUDPEcho = echo
            check(try AppSettings.decoded(settings.encoded()) == settings)
        }
        precondition(AppSettings.Background.UDPEcho(destinations: "\u{e9}") != .init(destinations: "e\u{301}"))
        print("PASS: missing Echo settings are Off with the defaults; wrong ones are refused; drafts stay as entered")
    }

    static func size() throws {
        let settings = AppSettings(), document = try settings.encoded()
        for count in [65_535, 65_536, 65_537, 1 << 20] {
            let padded = document + Data(repeating: 0x20, count: count - document.count)
            check(try AppSettings.decoded(padded) == settings)
            refuse(padded + Data("x".utf8), "a malformed document of \(count) bytes")
        }
        var large = settings
        large.background.periodicUDPEcho.destinations =
            (0..<65_536).map { "10.1.\($0 / 256).\($0 % 256)" }.joined(separator: ",\r\n")
        check(try AppSettings.decoded(large.encoded()) == large)
        print("PASS: a document has no size limit")
    }
}
