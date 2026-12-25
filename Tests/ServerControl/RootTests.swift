import Foundation

/// The actual app, root and form on UIHost with the engine double.
@main struct RootTests {
    @MainActor static func main() async throws {
        await editsAfterAFailedStart()
        await aReplacedWindow()
        try await everyInputReachesTheEngine()
    }

    @MainActor static func editsAfterAFailedStart() async {
        let window = AppWindow(AppProcess(Socks5App()))
        await window.replace("Listen Port", with: "99999")
        await window.press("Start")
        let refusal = "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535. Then press Start."
        await window.expect("the refusal") { window.texts.contains(refusal) && window.button("Stop").enabled }
        await window.replace("Listen Port", with: "20001")
        await window.replace("Workers", with: "2")
        await window.settle(50)
        precondition(EngineProbe.starts == 0 && window.texts.contains(refusal) && window.field("Listen Port").enabled,
                     "Correcting a refused configuration started the server")
        await window.press("Start")
        await window.expect("a start with the corrected port") {
            EngineProbe.lastConfiguration.contains("port: 20001") && window.texts.contains("Running")
                && !window.field("Workers").enabled
        }
        // Text still being composed can arrive after Start has disabled the field.
        window.field("Bind Interface").text.wrappedValue = "en0"
        await window.expect("a restart with the last edit") {
            EngineProbe.starts == 2 && EngineProbe.lastConfiguration.contains("bind-interface: 'en0'")
        }
        await window.press("Stop")
        await window.expect("the stopped server") { window.texts.contains("Stopped") && !window.button("Stop").enabled }

        EngineProbe.failNext(-1)
        await window.press("Start")
        let exit = "Server exited (-1). Check settings, then press Start."
        await window.expect("the failed start") { EngineProbe.starts == 3 && window.texts.contains(exit) }
        await window.replace("Auth Username", with: "user")
        await window.replace("Auth Password", with: "secret")
        await window.settle(50)
        precondition(EngineProbe.starts == 3 && window.texts.contains(exit),
                     "Entering credentials after a failed start started the server")
        await window.press("Start")
        await window.expect("a start with both credentials") {
            EngineProbe.lastConfiguration.contains("username: 'user'\n  password: 'secret'")
        }
        await window.press("Stop")
        await window.expect("the stopped server") { window.texts.contains("Stopped") }
        print("PASS: after a failed start only the Start button starts the server; a running one follows its form")
    }

    @MainActor static func aReplacedWindow() async {
        let process = AppProcess(Socks5App())
        let count = EngineProbe.starts
        var window = AppWindow(process)
        await window.replace("Listen Port", with: "20002")
        await window.press("Start")
        await window.expect("the running server") { EngineProbe.starts == count + 1 }
        window = AppWindow(process)
        await window.settle(50)
        precondition(EngineProbe.starts == count + 1 && window.texts.contains("Running"),
                     "A new window lost the running server")
        precondition(window.field("Listen Port").text.wrappedValue == "20002" && !window.field("Listen Port").enabled)
        await window.press("Stop")
        await window.expect("the stopped server") { window.texts.contains("Stopped") }
        await window.press("Start")
        await window.expect("the second start") { EngineProbe.starts == count + 2 }
        await window.press("Stop")
        await window.expect("the stopped server") { window.texts.contains("Stopped") }
        precondition(!EngineProbe.overlapped)
        print("PASS: a new window shows and stops the server that an earlier window started")
    }

    @MainActor static func everyInputReachesTheEngine() async throws {
        let window = AppWindow(AppProcess(Socks5App()))
        var entered = ServerSettings()
        for (name, path, text) in [
            ("Workers", \ServerSettings.workers, "2"), ("Listen Address", \.listenAddress, "127.0.0.1"),
            ("Listen Port", \.listenPort, "20003"), ("UDP Listen Address", \.udpListenAddress, "127.0.0.2"),
            ("UDP Listen Port", \.udpListenPort, "20004"), ("Bind IPv4 Address", \.bindIPv4Address, "127.0.0.3"),
            ("Bind IPv6 Address", \.bindIPv6Address, "::1"), ("Bind Interface", \.bindInterface, "lo0"),
            ("Auth Username", \.authUsername, "user"), ("Auth Password", \.authPassword, "secret")
        ] {
            await window.replace(name, with: text)
            entered[keyPath: path] = text
        }
        window.visit { node, _ in (node.element as? ToggleElement)?.isOn.wrappedValue = true }
        entered.listenIPv6Only = true
        let configuration = try entered.configuration()
        await window.press("Start")
        await window.expect("a start with every input") { EngineProbe.lastConfiguration == configuration }
        await window.press("Stop")
        await window.expect("the stopped server") { window.texts.contains("Stopped") }
        print("PASS: each of the eleven inputs reaches the engine as its own option")
    }
}
