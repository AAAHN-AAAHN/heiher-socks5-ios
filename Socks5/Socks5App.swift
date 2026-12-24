//
//  Socks5App.swift
//  Socks5
//

import SwiftUI

/// Owns the settings and every service for the life of the app; iOS can discard and rebuild the window.
@main
@MainActor
struct Socks5App: App {
    @StateObject private var settings: SettingsStore
    @StateObject private var server = ServerController()
    @StateObject private var keepAlive = BackgroundKeepAlive()
    @StateObject private var udpEcho: PeriodicUDPEchoModel
    @State private var appliedChoice: SettingsStore.Change?

    init() {
        let settings = SettingsStore()
        _settings = StateObject(wrappedValue: settings)
        _udpEcho = StateObject(wrappedValue: PeriodicUDPEchoModel(save: { value in
            settings.set(\.background.periodicUDPEcho,
                         .init(enabled: value.enabled, destinations: value.destinations, period: value.period))
        }, prepareObserver: {
            // The server counts its own sockets. Echo adds those of its client.
            guard let writer = SocketIOWriter() else { return nil }
            return { address, bytes, sent in
                address.withSockAddr { writer.record($0, length: $1, bytes: bytes, sent: sent) }
            }
        }))
    }

    var body: some Scene {
        WindowGroup {
            AppRoot(settings: settings, server: server, keepAlive: keepAlive, udpEcho: udpEcho,
                    appliedChoice: $appliedChoice)
        }
    }
}
