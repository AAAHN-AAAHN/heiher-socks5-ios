import Foundation
#if canImport(Combine)
import Combine
#endif

/// The actual controller and settings; only the blocking engine is substituted.
@main struct ServerTests {
    @MainActor static func main() async throws {
        try await replacesOneInvocationAtATime()
        try await startsOnlyOnRequest()
        try await appliesExactBytes()
        await publishesTheAdmittedRun()
        await publishesEveryStatus()
        precondition(!EngineProbe.overlapped, "Two engine invocations overlapped")
    }

    @MainActor static func replacesOneInvocationAtATime() async throws {
        let server = ServerController()
        var value = ServerSettings()
        server.apply(value, running: false, start: true)
        precondition(!server.isRunning && server.status == "Stopped" && EngineProbe.starts == 0)
        server.apply(value, running: true, start: true)
        await waitUntil { EngineProbe.starts == 1 }
        for index in 0..<100 { server.apply(value, running: true, start: index % 2 == 0) }
        precondition(server.isRunning && EngineProbe.starts == 1, "The same intent started a second server")
        print("PASS: a restored Stop stays stopped; a Start runs once however often it is applied")

        value.listenPort = "12345"
        server.apply(value, running: true)
        await waitUntil { EngineProbe.starts == 2 && server.status == "Running" }
        precondition(EngineProbe.lastConfiguration.contains("port: 12345"))
        value.listenPort = "20001"
        server.apply(value, running: true)
        value.listenPort = "20002"
        server.apply(value, running: true)
        await waitUntil { EngineProbe.starts == 3 && server.status == "Running" }
        precondition(EngineProbe.lastConfiguration.contains("port: 20002"), "A superseded edit was started")
        print("PASS: an edit replaces a running server; of several edits only the last one starts")

        for _ in 0..<50 {
            server.apply(value, running: false)
            server.apply(value, running: true, start: true)
            await waitUntil { server.status == "Running" }
        }
        value.listenPort = "20003"
        server.apply(value, running: true)
        server.apply(value, running: false)
        await waitUntil { !server.isRunning }
        precondition(server.status == "Stopped" && !EngineProbe.lastConfiguration.contains("port: 20003"))
        server.apply(value, running: true, start: true)
        server.apply(value, running: false)
        await waitUntil { !server.isRunning }
        precondition(server.status == "Stopped")
        print("PASS: rapid Stop and Start are serialized; the last Stop wins over a queued replacement")
    }

    /// A server that failed or exited waits for an explicit request, whatever is edited meanwhile.
    @MainActor static func startsOnlyOnRequest() async throws {
        let server = ServerController()
        var valid = ServerSettings()
        var invalid = valid
        invalid.listenPort = "99999"

        func editsDoNotStart(_ status: String) async {
            let count = EngineProbe.starts
            for port in ["9999", "999", "invalid", "20010", "20011"] {
                valid.listenPort = port
                server.apply(valid, running: true)
                try? await Task.sleep(for: .milliseconds(5))
                precondition(!server.isRunning && server.run == nil && EngineProbe.starts == count,
                             "An edit started an idle server")
                precondition(server.status == status, "An edit hid why the server is not running")
            }
        }
        func startRunsTheLatestEdit() async {
            let count = EngineProbe.starts
            server.apply(valid, running: true, start: true)
            await waitUntil { EngineProbe.starts == count + 1 }
            precondition(server.isRunning && EngineProbe.lastConfiguration.contains("port: 20011"))
        }

        let count = EngineProbe.starts
        server.apply(invalid, running: true, start: true)
        precondition(!server.isRunning && EngineProbe.starts == count)
        let refusal = "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535. Then press Start."
        await editsDoNotStart(refusal)
        await startRunsTheLatestEdit()
        print("PASS: after a refused Start, edits do not start the server; Start runs the corrected settings")

        // A running server given invalid settings stops and then waits as well.
        server.apply(invalid, running: true)
        await waitUntil { !server.isRunning }
        await editsDoNotStart(refusal)
        await startRunsTheLatestEdit()
        server.apply(valid, running: false)
        await waitUntil { !server.isRunning }
        print("PASS: an invalid replacement stops the old server and waits for Start")

        for result: Int32 in [0, -1, -7] {
            EngineProbe.failNext(result)
            let count = EngineProbe.starts
            server.apply(valid, running: true, start: true)
            await waitUntil { !server.isRunning }
            precondition(EngineProbe.starts == count + 1)
            await editsDoNotStart("Server exited (\(result)). Check settings, then press Start.")
            await startRunsTheLatestEdit()
            server.apply(valid, running: false)
            await waitUntil { !server.isRunning }
        }
        print("PASS: an engine that returns by itself reports its result and waits for Start")

        server.apply(invalid, running: true, start: true)
        server.apply(invalid, running: false)
        precondition(server.status == "Stopped" && !server.isRunning)
        let stopped = EngineProbe.starts
        for value in [valid, invalid] { server.apply(value, running: false, start: true) }
        try await Task.sleep(for: .milliseconds(20))
        precondition(server.status == "Stopped" && !server.isRunning && EngineProbe.starts == stopped)
        print("PASS: Stop clears the error, and stopped settings never start")
    }

    /// Swift compares canonically equivalent text as equal; the engine compares bytes.
    @MainActor static func appliesExactBytes() async throws {
        let server = ServerController()
        for path in [\ServerSettings.authUsername, \ServerSettings.authPassword] {
            var value = ServerSettings()
            value.authUsername = "user"; value.authPassword = "password"
            value[keyPath: path] = "\u{e9}"
            let count = EngineProbe.starts
            server.apply(value, running: true, start: true)
            await waitUntil { EngineProbe.starts == count + 1 }
            value[keyPath: path] = "e\u{301}"
            server.apply(value, running: true)
            await waitUntil { EngineProbe.starts == count + 2 }
            let expected = try value.configuration()
            precondition(EngineProbe.lastConfiguration.utf8.elementsEqual(expected.utf8))
            server.apply(value, running: false)
            await waitUntil { !server.isRunning }
        }
        // One credential alone must never reach the engine as a server without login.
        for path in [\ServerSettings.authUsername, \ServerSettings.authPassword] {
            var value = ServerSettings()
            value[keyPath: path] = "only"
            let count = EngineProbe.starts
            server.apply(value, running: true, start: true)
            try await Task.sleep(for: .milliseconds(20))
            precondition(!server.isRunning && EngineProbe.starts == count)
            precondition(server.status.hasSuffix("Set both authentication fields or leave both empty. Then press Start."))
            server.apply(value, running: false)
        }
        print("PASS: credentials reach the engine byte for byte, and never one without the other")
    }

    @MainActor static func publishesTheAdmittedRun() async {
        let server = ServerController()
        var settings = ServerSettings()
        settings.authUsername = "first"
        settings.authPassword = "secret"
        var firstID: UUID?
        let observation = server.objectWillChange.sink { _ in
            guard firstID == nil, let run = server.run else { return }
            precondition(server.isRunning && server.status == "Running" && run.settings == settings)
            firstID = run.id
            server.apply(settings, running: false)
            precondition(server.run == nil && server.status == "Stopping")
        }
        defer { observation.cancel() }
        server.apply(settings, running: true, start: true)
        precondition(firstID != nil && server.run == nil)
        await waitUntil { !server.isRunning }
        precondition(server.status == "Stopped")
        print("PASS: a subscriber can stop the run it is being told about")

        server.apply(settings, running: true, start: true)
        let before = server.run!
        precondition(before.id != firstID && before.settings == settings)
        settings.authPassword = "edited"
        precondition(server.run!.settings.authPassword == "secret")
        server.apply(settings, running: true)
        precondition(server.run == nil)
        await waitUntil { server.run?.settings == settings }
        precondition(server.run!.id != before.id)
        server.apply(settings, running: false)
        precondition(server.run == nil)
        await waitUntil { !server.isRunning }
        EngineProbe.failNext(-1)
        server.apply(settings, running: true, start: true)
        await waitUntil { !server.isRunning }
        precondition(server.run == nil)
        print("PASS: each run has its own identity and settings; Stop, replacement and failure end it")
    }

    /// The screen changes only when the controller tells it to.
    @MainActor static func publishesEveryStatus() async {
        let server = ServerController()
        var published: [String] = []
        let observation = server.objectWillChange.sink { _ in published.append(server.status) }
        defer { observation.cancel() }
        let valid = ServerSettings()
        var invalid = valid
        invalid.workers = "0"
        server.apply(valid, running: true, start: true)
        server.apply(invalid, running: true)
        await waitUntil { !server.isRunning }
        server.apply(invalid, running: false)
        EngineProbe.failNext(-1)
        server.apply(valid, running: true, start: true)
        await waitUntil { !server.isRunning }
        precondition(published == ["Running", "Stopping",
                                   "Use 1-64 workers, a listen port of 1-65535, and a UDP port of 0-65535. Then press Start.",
                                   "Stopped", "Running", "Server exited (-1). Check settings, then press Start."], "\(published)")
        print("PASS: every status is published once: running, stopping, a refusal, stopped and an exit")
    }

    @MainActor static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        preconditionFailure("The controller did not reach the expected state")
    }
}
