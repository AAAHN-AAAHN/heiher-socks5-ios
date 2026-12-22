//
//  Socks5App.swift
//  Socks5
//

import SwiftUI

/// Owns the server for the life of the app; iOS can discard and rebuild the window.
@main
@MainActor
struct Socks5App: App {
    @StateObject private var server = ServerController()
    @State private var configuration = ServerSettings()
    @State private var requestedRunning = false

    var body: some Scene {
        WindowGroup {
            AppRoot(server: server, configuration: $configuration, requestedRunning: $requestedRunning)
        }
    }
}
