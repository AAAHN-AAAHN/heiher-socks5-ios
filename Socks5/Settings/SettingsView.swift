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

/// Why the saved settings cannot be edited yet. The roots show it above the server form.
@MainActor
struct SettingsNotice: View {
    @ObservedObject var settings: SettingsStore

    var body: some View {
        if let reason = settings.lockReason {
            Text(reason)
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
    }
}

/// The dialogs of the Settings tab. The root keeps them, because the alert can appear on every tab.
struct SettingsDialogs {
    var importing = false
    var exporting = false
    var preparingExport = false
    var alert = false
    /// The text of the alert, until the next one may open.
    var message: String?
    /// Why an export, a retry or the choice of a file failed. The store keeps a failed import.
    var failure: String?

    var isOpen: Bool { importing || exporting || preparingExport || message != nil }
}

extension View {
    /// Shows on whichever tab is open why a file operation failed. A reason waits while a dialog or
    /// the alert with another reason is open, and is kept until the user has closed its own alert.
    @MainActor func settingsAlert(_ settings: SettingsStore, _ dialogs: Binding<SettingsDialogs>) -> some View {
        let state = dialogs.wrappedValue
        let next = state.isOpen ? nil : state.failure ?? settings.importFailure
        // The alert is bound to a stored value. iOS 27 writes false twice when an alert closes, and the
        // second time a Binding with code of its own would read, and restore, the dialogs of the open alert.
        return alert("Settings", isPresented: dialogs.alert) {
            Button("OK") {}
        } message: { Text(state.message ?? "") }
        .onChange(of: state.alert) { _, open in
            guard !open, let seen = dialogs.wrappedValue.message else { return }
            if dialogs.wrappedValue.failure == seen { dialogs.wrappedValue.failure = nil }
            if settings.importFailure == seen { settings.clearImportFailure() }
            Task { @MainActor in
                // The second time must not close the next alert.
                try? await Task.sleep(for: .seconds(1))
                dialogs.wrappedValue.message = nil
            }
        }
        .onChange(of: next, initial: true) { _, next in
            guard let next else { return }
            dialogs.wrappedValue.message = next
            dialogs.wrappedValue.alert = true
        }
    }
}

@MainActor
struct SettingsView: View {
    @ObservedObject var settings: SettingsStore
    @Binding var dialogs: SettingsDialogs
    @State private var document = SettingsDocument(data: Data())
    @State private var fileRequest: UUID?
    @State private var exportRequest: UUID?
    @State private var importRequest: UUID?

    /// An older picker, export or retry reports nothing any more.
    private func beginFileRequest() -> UUID {
        let request = UUID()
        fileRequest = request
        return request
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Export JSON") {
                        let request = beginFileRequest()
                        let snapshot = settings.value
                        dialogs.preparingExport = true
                        Task { @MainActor in
                            defer { dialogs.preparingExport = false }
                            do {
                                let data = try await Task.detached(priority: .utility) {
                                    try snapshot.encoded()
                                }.value
                                guard fileRequest == request else { return }
                                document = SettingsDocument(data: data)
                                exportRequest = request
                                dialogs.exporting = true
                            } catch {
                                if fileRequest == request { dialogs.failure = error.localizedDescription }
                            }
                        }
                    }
                    .disabled(dialogs.preparingExport || settings.loadState != .ready)
                    Button("Import JSON") {
                        importRequest = beginFileRequest()
                        dialogs.importing = true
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
                                        if fileRequest == request { dialogs.failure = error.localizedDescription }
                                    }
                                }
                            }
                        } else {
                            Button("Retry Loading") { settings.retryLoad() }
                                .disabled(!settings.canRetryLoad)
                        }
                    }
                } else if let reason = settings.lockReason {
                    Section { Text(reason) }
                } else if settings.savePending {
                    Section { Text("Saving changes...") }
                }
            }
            .navigationTitle("Settings")
            .fileImporter(isPresented: $dialogs.importing, allowedContentTypes: [.json]) { [request = importRequest] result in
                guard let request, fileRequest == request else { return }
                switch result {
                case .success(let file):
                    // The reason for an older file must not cover this import.
                    settings.clearImportFailure()
                    Task { @MainActor in try? await settings.importFile(file) }
                case .failure(let error): dialogs.failure = error.localizedDescription
                }
            }
            .fileExporter(isPresented: $dialogs.exporting, document: document, contentType: .json,
                          defaultFilename: "Socks5-settings") { [request = exportRequest] result in
                guard let request, fileRequest == request else { return }
                if case .failure(let error) = result { dialogs.failure = error.localizedDescription }
            }
        }
    }
}
