import Foundation

/// The actual app, root and form on UIHost with the engine double.
@main struct RootTests {
    @MainActor static func main() async {
        await editsAfterAFailedStart()
        await aReplacedWindow()
    }

    @MainActor static func editsAfterAFailedStart() async {
        let app = AppHost(Socks5App.self, process: StateStorage())
        await app.replace("Listen Port", with: "99999")
        await app.press("Start")
        let refusal = "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535."
        precondition(app.texts.contains(refusal) && app.button("Stop").enabled)
        await app.replace("Listen Port", with: "20001")
        await app.replace("Workers", with: "2")
        await app.settle(50)
        precondition(EngineProbe.starts == 0 && app.texts.contains(refusal) && app.field("Listen Port").enabled,
                     "Correcting a refused configuration started the server")
        await app.press("Start")
        await app.settle(50)
        precondition(EngineProbe.starts == 1 && app.texts.contains("Running") && !app.field("Workers").enabled)
        precondition(EngineProbe.lastConfiguration.contains("port: 20001"))
        // Text still being composed can arrive after Start has disabled the field.
        app.field("Bind Interface").text.wrappedValue = "en0"
        await app.settle(50)
        precondition(EngineProbe.starts == 2 && EngineProbe.lastConfiguration.contains("bind-interface: 'en0'"))
        await app.press("Stop")
        await app.settle(50)
        precondition(app.texts.contains("Stopped") && !app.button("Stop").enabled)

        EngineProbe.failNext(-1)
        await app.press("Start")
        await app.settle(50)
        let exit = "Server exited (-1). Check settings, then press Start."
        precondition(EngineProbe.starts == 3 && app.texts.contains(exit))
        await app.replace("Auth Username", with: "user")
        await app.replace("Auth Password", with: "secret")
        await app.settle(50)
        precondition(EngineProbe.starts == 3 && app.texts.contains(exit),
                     "Entering credentials after a failed start started the server")
        await app.press("Start")
        await app.settle(50)
        precondition(EngineProbe.lastConfiguration.contains("password: 'secret'"))
        await app.press("Stop")
        await app.settle(50)
        print("PASS: after a failed start only the Start button starts the server; a running one follows its form")
    }

    @MainActor static func aReplacedWindow() async {
        let process = StateStorage()
        let count = EngineProbe.starts
        var app = AppHost(Socks5App.self, process: process)
        await app.replace("Listen Port", with: "20002")
        await app.press("Start")
        await app.settle(50)
        app = AppHost(Socks5App.self, process: process)
        await app.settle(50)
        precondition(EngineProbe.starts == count + 1 && app.texts.contains("Running"),
                     "A new window lost the running server")
        precondition(app.field("Listen Port").text.wrappedValue == "20002" && !app.field("Listen Port").enabled)
        await app.press("Stop")
        await app.settle(50)
        precondition(app.texts.contains("Stopped") && EngineProbe.starts == count + 1)
        await app.press("Start")
        await app.settle(50)
        precondition(EngineProbe.starts == count + 2 && !EngineProbe.overlapped)
        await app.press("Stop")
        await app.settle(50)
        print("PASS: a new window shows and stops the server that an earlier window started")
    }
}
