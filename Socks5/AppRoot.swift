import SwiftUI

@MainActor
struct AppRoot: View {
    @ObservedObject var settings: SettingsStore
    @ObservedObject var server: ServerController
    /// The Start/Stop choice that the server has received. It outlives the window, so that
    /// a new window does not repeat a restored Start.
    @Binding var appliedChoice: SettingsStore.Change?
    @State private var dialogs = SettingsDialogs()
    @Environment(\.scenePhase) private var scenePhase

    private var selectedTab: Binding<AppSettings.Tab> {
        Binding(get: { settings.value.selectedTab == .settings ? .settings : .server },
                set: { settings.set(\.selectedTab, $0) })
    }

    private func applySettings() {
        guard settings.loadState == .ready else { return }
        let choice = settings.serverRunningChange
        // A restored or imported Start is a request of its own. An edit is not.
        let start = choice.origin != .user && choice != appliedChoice
        appliedChoice = choice
        server.apply(settings.value.server, running: settings.value.serverRunning, start: start)
    }

    var body: some View {
        TabView(selection: selectedTab) {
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
                            errorMessage: settings.loadState == .ready ? settings.errorMessage : nil)
                    .disabled(settings.loadState != .ready)
            }
                .tabItem { Label("Server", systemImage: "network") }
                .tag(AppSettings.Tab.server)
            SettingsView(settings: settings, dialogs: $dialogs)
                .tabItem { Label("Settings", systemImage: "square.and.arrow.up") }
                .tag(AppSettings.Tab.settings)
        }
        .settingsAlert(settings, $dialogs)
        .onChange(of: settings.change, initial: true) { _, _ in applySettings() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { settings.retryLoad() } }
    }
}
