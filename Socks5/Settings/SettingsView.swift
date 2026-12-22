import SwiftUI
import UniformTypeIdentifiers

struct SettingsDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw SettingsError.invalid("The selected item is not a JSON file.")
        }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Why the saved settings cannot be edited yet. The roots show it above every locked input.
@MainActor
struct SettingsNotice: View {
    @ObservedObject var settings: SettingsStore

    var body: some View {
        if settings.loadState != .ready {
            Text(settings.errorMessage ?? "Loading saved settings...")
                .font(.footnote)
                .padding()
        }
    }
}

extension View {
    /// The outcome of the latest file operation, shown on whichever tab is open.
    func settingsAlert(_ message: Binding<String?>) -> some View {
        alert("Settings", isPresented: Binding(get: { message.wrappedValue != nil },
                                               set: { if !$0 { message.wrappedValue = nil } })) {
            Button("OK") { message.wrappedValue = nil }
        } message: { Text(message.wrappedValue ?? "") }
    }
}

@MainActor
struct SettingsView: View {
    @ObservedObject var settings: SettingsStore
    @Binding var message: String?
    @State private var importing = false
    @State private var exporting = false
    @State private var preparingExport = false
    @State private var document = SettingsDocument(data: Data())
    @State private var fileRequest: UUID?
    @State private var exportRequest: UUID?

    private func beginFileRequest() -> UUID {
        let request = UUID()
        fileRequest = request
        message = nil
        return request
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Export JSON") {
                        let request = beginFileRequest()
                        let snapshot = settings.value
                        preparingExport = true
                        Task { @MainActor in
                            defer { preparingExport = false }
                            do {
                                let data = try await Task.detached(priority: .utility) {
                                    try snapshot.encoded()
                                }.value
                                guard fileRequest == request else { return }
                                document = SettingsDocument(data: data)
                                exportRequest = request
                                exporting = true
                            } catch {
                                if fileRequest == request { message = error.localizedDescription }
                            }
                        }
                    }
                    .disabled(preparingExport || settings.loadState != .ready)
                    Button("Import JSON") {
                        _ = beginFileRequest()
                        importing = true
                    }
                } header: {
                    Text("Configuration")
                } footer: {
                    Text("Server and Background settings, the Start/Stop choice and the last tab are saved automatically. Changes take effect before saving finishes. Import applies the complete configuration after it is saved, restarting the server if needed.")
                }
                Section {
                    Text("Exported JSON includes the authentication password in plain text. Keep the file private and only import trusted configurations.")
                    Text("Enabled services resume when you open the app. iOS does not let the app relaunch itself after termination.")
                }
                .font(.footnote)
                if settings.isImporting {
                    Section { Text("Importing settings...") }
                }
                if let error = settings.errorMessage {
                    Section("Storage error") {
                        Text(error)
                        if settings.loadState == .ready {
                            Button("Retry Save") {
                                let request = beginFileRequest()
                                Task { @MainActor in
                                    do { try await settings.flush() }
                                    catch {
                                        if fileRequest == request { message = error.localizedDescription }
                                    }
                                }
                            }
                        } else {
                            Button("Retry Loading") { settings.retryLoad() }
                                .disabled(settings.loadState == .loading)
                        }
                    }
                } else if settings.loadState == .loading {
                    Section { Text("Loading saved settings...") }
                } else if settings.savePending {
                    Section { Text("Saving changes...") }
                }
            }
            .navigationTitle("Settings")
            .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
                let request = beginFileRequest()
                Task { @MainActor in
                    do { try await settings.importFile(result.get()) }
                    catch {
                        if fileRequest == request { message = error.localizedDescription }
                    }
                }
            }
            .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                          defaultFilename: "Socks5-settings") { [request = exportRequest] result in
                guard let request, fileRequest == request else { return }
                if case .failure(let error) = result { message = error.localizedDescription }
            }
        }
    }
}
