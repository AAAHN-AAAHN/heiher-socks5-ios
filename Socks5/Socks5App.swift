//
//  Socks5App.swift
//  Socks5
//

import SwiftUI

/// Owns the services for the life of the app; iOS can discard and rebuild the window.
@main
@MainActor
struct Socks5App: App {
    @StateObject private var keepAlive = BackgroundKeepAlive()
    @StateObject private var udpEcho = PeriodicUDPEchoModel()

    var body: some Scene {
        WindowGroup {
            AppRoot(keepAlive: keepAlive, udpEcho: udpEcho)
        }
    }
}
