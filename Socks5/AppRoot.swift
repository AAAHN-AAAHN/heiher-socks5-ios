import SwiftUI

/// Connects the settings, the server and the background services with each other and with the tabs.
@MainActor
struct AppRoot: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var server: ServerController
    let keepAlive: BackgroundKeepAlive
    let udpEcho: PeriodicUDPEchoModel
    /// The Start/Stop choice that the server has received. It outlives the window, so that
    /// a new window does not repeat a restored Start.
    @Binding var appliedChoice: SettingsStore.Change?
    @State private var dialogs = SettingsDialogs()
    @Environment(\.scenePhase) private var scenePhase

    /// Why the latest choices are not saved. A failure to read the file is shown as `lockReason`.
    private var saveError: String? { settings.loadState == .ready ? settings.errorMessage : nil }

    /// A choice reaches its service first, whether it can be saved or not.
    private func background(_ path: WritableKeyPath<AppSettings, Bool>, _ apply: @escaping (Bool) -> Void) -> Binding<Bool> {
        Binding(get: { settings.value[keyPath: path] }, set: { value in
            apply(value)
            settings.set(path, value)
        })
    }

    /// Gives loaded, imported and edited settings to the services. Those that a service already has change nothing.
    private func applySettings() {
        guard settings.loadState == .ready else { return }
        let background = settings.value.background
        if keepAlive.locationEnabled != background.continuousLocation {
            keepAlive.setLocation(background.continuousLocation)
        }
        keepAlive.syncAudio(background.silentAudio)
        let echo = PeriodicUDPEchoSettings(enabled: background.periodicUDPEcho.enabled,
                                           destinations: background.periodicUDPEcho.destinations,
                                           period: background.periodicUDPEcho.period)
        if udpEcho.settings != echo { udpEcho.restore(echo) }
        let choice = settings.serverRunningChange
        // A restored or imported Start is a request of its own. An edit is not.
        let start = choice.origin != .user && choice != appliedChoice
        appliedChoice = choice
        server.apply(settings.value.server, running: settings.value.serverRunning, start: start)
        connectEcho()
    }

    /// Echo gets the listener and the credentials of the running server, not the values being edited.
    private func connectEcho() {
        guard let run = server.run else {
            udpEcho.setServer(resolve: nil, runID: nil)
            return
        }
        let credentials: Socks5UDPClient.Credentials? = run.settings.authUsername.isEmpty ? nil :
            .init(username: run.settings.authUsername, password: run.settings.authPassword)
        let preferIPv4 = Socks5UDPClient.Address(host: run.settings.udpListenAddress, port: 0)?.family == AF_INET
        udpEcho.setServer(resolve: {
            guard let endpoint = Socks5ServerEndpoint.resolve(preferIPv4: preferIPv4) else { return nil }
            return .init(server: endpoint, credentials: credentials)
        }, runID: run.id)
    }

    var body: some View {
        TabView(selection: settings.binding(\.selectedTab)) {
            VStack {
                // The app opens this tab if it cannot read the file that names the last one.
                if settings.errorMessage != nil { SettingsNotice(settings: settings) }
                TrafficStatisticsView(isVisible: settings.value.selectedTab == .statistics)
            }
            .tabItem { Label("Statistics", systemImage: "chart.bar") }
            .tag(AppSettings.Tab.statistics)
            ScrollView {
                SettingsNotice(settings: settings)
                ContentView(configuration: settings.binding(\.server), server: server,
                            start: {
                                settings.set(\.serverRunning, true)
                                server.apply(settings.value.server, running: settings.value.serverRunning, start: true)
                            }, stop: {
                                settings.set(\.serverRunning, false)
                                server.apply(settings.value.server, running: settings.value.serverRunning)
                            }, stopEnabled: server.isRunning || settings.value.serverRunning,
                            errorMessage: saveError)
                    .disabled(settings.loadState != .ready)
            }
            .tabItem { Label("Server", systemImage: "network") }
            .tag(AppSettings.Tab.server)
            VStack {
                if let saveError {
                    Text(saveError)
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                BackgroundKeepAliveView(keepAlive: keepAlive, udpEcho: udpEcho,
                                        locationEnabled: background(\.background.continuousLocation, keepAlive.setLocation),
                                        audioEnabled: background(\.background.silentAudio, keepAlive.setAudio),
                                        echoLock: settings.lockReason)
            }
            .tabItem { Label("Background", systemImage: "switch.2") }
            .tag(AppSettings.Tab.background)
            SettingsView(settings: settings, dialogs: $dialogs)
                .tabItem { Label("Settings", systemImage: "square.and.arrow.up") }
                .tag(AppSettings.Tab.settings)
        }
        .settingsAlert(settings, $dialogs)
        .onChange(of: settings.change, initial: true) { _, _ in applySettings() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { settings.retryLoad() } }
        .onReceive(server.objectWillChange) { connectEcho() }
        .modifier(BackgroundKeepAliveEvents(keepAlive: keepAlive))
    }
}
