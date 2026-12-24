import Foundation
#if canImport(Combine)
import Combine
#endif

/// User intent and UI publication. Scheduling and file I/O have separate owners.
@MainActor
final class PeriodicUDPEchoModel: @MainActor ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private(set) var settings = PeriodicUDPEchoSettings()
    private(set) var state = "Off"
    private(set) var sentCount: UInt64 = 0
    private(set) var storageError: String?
    /// The stored settings are known, or damaged and thus lost. An edit before
    /// that would store defaults for the fields that it does not change.
    private(set) var isLoaded: Bool
    var enabled: Bool { settings.enabled }
    var destinations: String { settings.destinations }
    var period: String { settings.period }

    private let store: PeriodicUDPEchoStore?
    private let save: (@MainActor (PeriodicUDPEchoSettings) -> Void)?
    private var service: PeriodicUDPEchoService!
    private var saveTicket: UUID?

    init(store: PeriodicUDPEchoStore? = .init(),
         save: (@MainActor (PeriodicUDPEchoSettings) -> Void)? = nil,
         prepareObserver: (@Sendable () -> PeriodicUDPEchoService.IOObserver?)? = nil) {
        self.store = save == nil ? store : nil
        self.save = save
        isLoaded = self.store == nil
        service = PeriodicUDPEchoService(prepareObserver: prepareObserver) { [weak self] value in
            Task { @MainActor [weak self] in
                guard let self, service.isCurrent(value.generation),
                      state != value.text || sentCount != value.sentCount else { return }
                state = value.text
                sentCount = value.sentCount
                objectWillChange.send()
            }
        }
        load()
    }

    deinit { service.shutdown() }

    func setEnabled(_ value: Bool) { edit { $0.enabled = value } }
    func setDestinations(_ value: String) { edit { $0.destinations = value } }
    func setPeriod(_ value: String) { edit { $0.period = value } }

    /// Takes settings that their owner has already stored.
    func restore(_ value: PeriodicUDPEchoSettings) {
        apply(value)
        objectWillChange.send()
    }

    func setServer(resolve: PeriodicUDPEchoService.ServerResolver?, runID: UUID?) {
        service.setServer(resolve: resolve, runID: runID)
    }

    /// Repeats the failed load or save. A damaged file is replaced.
    func retryStorage() {
        storageError = nil
        if isLoaded { persist() } else { load() }
        objectWillChange.send()
    }

    private func edit(_ change: (inout PeriodicUDPEchoSettings) -> Void) {
        guard isLoaded else { return }
        var next = settings
        change(&next)
        apply(next)
        persist()
        // Every field is settled before reentrant observers can accept a newer intent.
        objectWillChange.send()
    }

    private func apply(_ value: PeriodicUDPEchoSettings) {
        guard value != settings else { return }
        if value.enabled && !settings.enabled { sentCount = 0 }
        settings = value
        state = value.enabled ? "Preparing UDP Echo" : "Off"
        service.update(value)
    }

    private func load() {
        store?.load { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, !isLoaded else { return }
                switch result {
                case .success(let value):
                    isLoaded = true
                    if let value { apply(value) }
                case .failure(let error):
                    // A file that cannot be read now may still hold the settings.
                    isLoaded = error is DecodingError
                    storageError = error.localizedDescription
                }
                objectWillChange.send()
            }
        }
    }

    private func persist() {
        save?(settings)
        guard let store else { return }
        let ticket = UUID()
        saveTicket = ticket
        store.save(settings) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, saveTicket == ticket else { return }
                if case .failure(let error) = result { storageError = error.localizedDescription }
                else { storageError = nil }
                objectWillChange.send()
            }
        }
    }
}
