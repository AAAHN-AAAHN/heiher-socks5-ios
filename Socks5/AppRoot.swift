import SwiftUI

/// Standalone server control: options and intent are memory-only in this branch.
@MainActor
struct AppRoot: View {
    @ObservedObject var server: ServerController
    @Binding var configuration: ServerSettings
    @Binding var requestedRunning: Bool

    var body: some View {
        ScrollView {
            ContentView(configuration: $configuration, server: server,
                        start: {
                            requestedRunning = true
                            server.apply(configuration, running: true, start: true)
                        }, stop: {
                            requestedRunning = false
                            server.apply(configuration, running: false)
                        }, stopEnabled: server.isRunning || requestedRunning)
        }
        .onChange(of: configuration) { _, value in
            // An edit reaches a running server only; starting is the button's request.
            server.apply(value, running: requestedRunning)
        }
    }
}
