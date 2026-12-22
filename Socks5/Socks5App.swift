//
//  Socks5App.swift
//  Socks5
//

import SwiftUI

/// Owns the settings and the server for the life of the app; iOS can discard and rebuild the window.
@main
@MainActor
struct Socks5App: App {
    @StateObject private var settings = SettingsStore()
    @StateObject private var server = ServerController()
    @State private var appliedChoice: SettingsStore.Change?

    var body: some Scene {
        WindowGroup {
            AppRoot(settings: settings, server: server, appliedChoice: $appliedChoice)
        }
    }
}
