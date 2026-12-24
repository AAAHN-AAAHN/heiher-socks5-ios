import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Owns scheduling and target policy; all network I/O belongs to Socks5UDPClient.
final class PeriodicUDPEchoService: @unchecked Sendable {
    typealias IOObserver = @Sendable (Socks5UDPClient.Address, Int, Bool) -> Void
    typealias ServerResolver = @Sendable () -> Socks5UDPClient.Configuration?

    struct State: Sendable, Equatable {
        let generation: UInt64
        let text: String
        let sentCount: UInt64
    }

    struct Plan {
        let targets: [[Socks5UDPClient.Address]]
        let interval: UInt64
    }

    enum InputError: LocalizedError {
        case invalid(String), cancelled
        var errorDescription: String? {
            switch self {
            case .invalid(let text): return text
            case .cancelled: return nil
            }
        }
    }

    private struct Request {
        let settings: PeriodicUDPEchoSettings
        let resolver: ServerResolver?
        let generation: UInt64
        let edit: UInt64            // The generation these settings came with.
        let episode: UInt64         // The one of the last change from Off to On.
    }

    /// One address family: its association and its rounds.
    private final class Slot {
        var client: Socks5UDPClient?
        var usedAt: UInt64?         // Last use of a ready association.
        var idleEnd: UInt64 = 0     // How long the last association was unused when it ended.
        var retries = 0
        var retryAt: UInt64?        // Without a client, when to connect again.
        var nextRound: UInt64?      // Rounds stay on the grid of the first one.
        var cursor: Int?            // Next target of the round in progress.
        var batchAt: UInt64 = 0
        var blocked = false
        var sent = false
        var roundFailed = false
        var error: String?
        /// Connected, or at rest until shortly before the next round.
        var isPrepared: Bool { client.map(\.isReady) ?? (retryAt != nil && error == nil) }
    }

    private let queue = DispatchQueue(label: "background.udp-echo.network", qos: .utility)
    private let admission = Socks5UDPClient.Admission()
    private let ingress = NSLock()
    private var latest = PeriodicUDPEchoSettings()
    private var edit: UInt64 = 0
    private var episode: UInt64 = 0
    private var resolver: ServerResolver?
    private var runID: UUID?
    private var pending: Request?
    private var queued = false
    private var closed = false

    private var timer: DispatchSourceTimer!
    private var current: Request?
    private var plan: Plan?
    private var server: Socks5UDPClient.Configuration?
    private var slots = [Slot(), Slot()]
    private var prepareAt: UInt64?
    private var observer: IOObserver?
    private let prepareObserver: (@Sendable () -> IOObserver?)?
    private let onState: @Sendable (State) -> Void
    private var shown: State?
    private var sentCount: UInt64 = 0
    private var publishAfter: UInt64 = 0
    private var countPublicationAt: UInt64?
    private var driving = false
    private var idleLimit = PeriodicUDPEchoService.serverIdleLimit
    private static let payload: [UInt8] = [0]
    private static let second: UInt64 = 1_000_000_000
    /// The app's server ends an association that was unused for this long. One
    /// that pauses for almost as long is replaced in time for its next round.
    private static let serverIdleLimit = 60 * second
    /// Datagrams handed to a relay at once. Its receive buffer holds this many
    /// unread ones; a larger round would overflow it before the server reads.
    private static let batchLimit = 512

    init(prepareObserver: (@Sendable () -> IOObserver?)? = nil,
         onState: @escaping @Sendable (State) -> Void) {
        self.prepareObserver = prepareObserver
        self.onState = onState
        timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.setEventHandler { [weak self] in self?.drive() }
        timer.schedule(deadline: .distantFuture)
        timer.resume()
    }

    deinit {
        _ = admission.begin(enabled: false)
        timer.cancel()
        let clients = slots.compactMap(\.client)
        queue.async { clients.forEach { $0.stop() } }
    }

    func isCurrent(_ generation: UInt64) -> Bool { admission.isCurrent(generation) }

    /// The admission generation changes synchronously, before any queued parsing.
    func update(_ settings: PeriodicUDPEchoSettings) {
        enqueue {
            // New destinations or a new period use the same associations.
            edit = admission.begin(enabled: settings.enabled,
                                   keepsConnections: settings.enabled && latest.enabled)
            if settings.enabled && !latest.enabled { episode = edit }
            latest = settings
            return edit
        }
    }

    func setServer(resolve: ServerResolver?, runID: UUID?) {
        enqueue {
            guard self.runID != runID || (resolver == nil) != (resolve == nil) else { return nil }
            self.runID = resolve == nil ? nil : runID
            resolver = resolve
            return admission.begin(enabled: latest.enabled)
        }
    }

    func shutdown() {
        ingress.lock()
        guard !closed else { ingress.unlock(); return }
        closed = true
        pending = nil
        _ = admission.begin(enabled: false)
        ingress.unlock()
        queue.async {
            self.timer.cancel()
            self.slots.forEach(self.close)
            self.current = nil
            self.plan = nil
            self.observer = nil
        }
    }

    private func enqueue(_ change: () -> UInt64?) {
        ingress.lock()
        guard !closed, let generation = change() else { ingress.unlock(); return }
        pending = Request(settings: latest, resolver: resolver, generation: generation,
                          edit: edit, episode: episode)
        let start = !queued
        queued = true
        ingress.unlock()
        if start { queue.async { self.acceptLatest() } }
    }

    private func acceptLatest() {
        ingress.lock()
        let request = pending
        pending = nil
        queued = false
        ingress.unlock()
        guard let request, admission.isCurrent(request.generation) else { return }
        let edited = current?.edit != request.edit
        let reconnects = current.map { !admission.keepsConnection($0.generation) } ?? true
        if current?.episode != request.episode { sentCount = 0 }
        current = request
        // Not even a cancelled parse may leave the plan of older settings.
        if edited { plan = nil }
        prepareAt = nil
        if reconnects {
            server = nil
            idleLimit = Self.serverIdleLimit
        }
        for slot in slots {
            if edited { slot.nextRound = nil }
            if reconnects {
                close(slot)
                slot.idleEnd = 0
                slot.retries = 0
            }
            slot.cursor = nil
            slot.retryAt = nil
            slot.sent = false
            slot.error = nil
        }
        guard request.settings.enabled else {
            show("Off")
            armTimer()
            return
        }
        do {
            if plan == nil {
                plan = try Self.parse(request.settings) { self.admission.isCurrent(request.generation) }
            }
        } catch InputError.cancelled {
            return
        } catch {
            show(error.localizedDescription)
            armTimer()
            return
        }
        drive()
    }

    static func parse(_ settings: PeriodicUDPEchoSettings,
                      isCurrent: () -> Bool = { true }) throws -> Plan {
        let periodError = InputError.invalid("Period must be a positive integer number of milliseconds within the timer range.")
        let maximum = UInt64(Int64.max) / 1_000_000
        var milliseconds: UInt64 = 0
        var digitSeen = false
        var trailingSpace = false
        var scanned = 0
        for scalar in settings.period.unicodeScalars {
            if scanned & 1023 == 0, !isCurrent() { throw InputError.cancelled }
            scanned &+= 1
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if digitSeen { trailingSpace = true }
                continue
            }
            guard !trailingSpace, (48...57).contains(scalar.value) else { throw periodError }
            let digit = UInt64(scalar.value - 48)
            guard milliseconds <= (maximum - digit) / 10 else { throw periodError }
            milliseconds = milliseconds * 10 + digit
            digitSeen = true
        }
        guard digitSeen, milliseconds > 0 else { throw periodError }
        let raw = settings.destinations
        let scalars = raw.unicodeScalars
        var first: String.Index?
        var end: String.Index?
        var targets = [[Socks5UDPClient.Address](), [Socks5UDPClient.Address]()]
        var seen = Set<Socks5UDPClient.Address>()
        func finish() throws {
            guard let first, let end else { return }
            // Numeric IP grammar is at most 45 bytes; the input/file itself has no byte cap.
            guard raw.utf8.distance(from: first, to: end) <= 45,
                  let address = Socks5UDPClient.Address(host: String(raw[first..<end]), port: 7),
                  !address.requiresScope else {
                throw InputError.invalid("Enter numeric IPv4 or IPv6 addresses without interface scopes or link-local scopes.")
            }
            if seen.insert(address).inserted {
                guard seen.count <= 65_536 else {
                    throw InputError.invalid("At most 65,536 unique destination IP addresses are supported.")
                }
                targets[address.family == AF_INET ? 0 : 1].append(address)
            }
        }
        scanned = 0
        for index in scalars.indices {
            if scanned & 1023 == 0, !isCurrent() { throw InputError.cancelled }
            scanned &+= 1
            let scalar = scalars[index]
            if scalar == "," || CharacterSet.newlines.contains(scalar) {
                try finish()
                first = nil
                end = nil
            } else if !CharacterSet.whitespaces.contains(scalar) {
                if first == nil { first = index }
                end = scalars.index(after: index)
            }
        }
        try finish()
        guard isCurrent() else { throw InputError.cancelled }
        guard !seen.isEmpty else { throw InputError.invalid("Enter at least one destination IP address.") }
        return Plan(targets: targets, interval: milliseconds * 1_000_000)
    }

    private func close(_ slot: Slot) {
        slot.client?.stop()
        slot.client = nil
        slot.usedAt = nil
        slot.cursor = nil
        slot.blocked = false
    }

    private func drive() {
        guard !driving else { return }
        driving = true
        defer { driving = false; armTimer() }
        guard let current, admission.permits(current.generation), let plan else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if server == nil {
            guard let resolve = current.resolver else {
                show("Waiting for SOCKS5 server")
                return
            }
            if let prepareAt, now < prepareAt { return }
            guard let value = resolve() else {
                prepareAt = Self.after(now, Self.second)
                show("Waiting for SOCKS5 listener")
                return
            }
            guard admission.permits(current.generation) else { return }
            server = value
        }
        if observer == nil {
            if let prepareAt, now < prepareAt { return }
            if let prepareObserver {
                guard let value = prepareObserver() else {
                    prepareAt = Self.after(now, Self.second)
                    show("Waiting for traffic statistics")
                    return
                }
                observer = value
            } else {
                observer = { _, _, _ in }
            }
        }
        prepareAt = nil
        guard admission.permits(current.generation), let server, let observer else { return }
        for (index, targets) in plan.targets.enumerated() {
            let slot = slots[index]
            guard !targets.isEmpty else { close(slot); continue }
            if let renewal = renewal(of: slot, now: now), now >= renewal { close(slot) }
            if let client = slot.client {
                client.advance(now: now)
            } else if slot.retryAt.map({ now >= $0 }) ?? true {
                slot.retryAt = nil
                let client = Socks5UDPClient(queue: queue, admission: admission,
                                            generation: current.generation, onEvent: { [weak self] event in
                    self?.event(event, index: index)
                }, observe: observer)
                slot.client = client
                client.start(configuration: server, now: now)
            }
            sendBatch(slot, to: targets, every: plan.interval, generation: current.generation)
        }
        showProgress()
    }

    /// How long before a round its connection is replaced.
    private var renewalLead: UInt64 { min(Socks5UDPClient.setupLimit, idleLimit / 2) }

    /// When to replace an association that will have paused for too long at its
    /// next round. Nil while that round can use it, even if its timer is late.
    private func renewal(of slot: Slot, now: UInt64) -> UInt64? {
        guard slot.cursor == nil, let usedAt = slot.usedAt else { return nil }
        let round = slot.nextRound ?? now
        if round - usedAt > idleLimit - renewalLead { return round - renewalLead }
        // After a suspension the server may have ended it already.
        return now - usedAt > idleLimit ? now : nil
    }

    private func event(_ event: Socks5UDPClient.Event, index: Int) {
        let slot = slots[index]
        let now = DispatchTime.now().uptimeNanoseconds
        switch event {
        case .ready:
            slot.usedAt = now
            slot.retries = 0
            slot.error = nil
            // Rounds that passed without a connection are skipped, not sent late.
            if let plan, let round = slot.nextRound {
                slot.nextRound = Self.next(round, every: plan.interval, after: now)
            }
        case .writable:
            slot.blocked = false
        case .failed(let message):
            let pause = slot.cursor == nil ? slot.usedAt.map { now - $0 } ?? 0 : 0
            let before = slot.idleEnd
            slot.idleEnd = pause
            close(slot)
            if let round = slot.nextRound, pause >= Self.second {
                // One unused association can end for any reason. A second end in a
                // row after a similar pause shows the limit of the server.
                if max(before, pause) - min(before, pause) <= pause / 8 { idleLimit = min(idleLimit, before, pause) }
                // Connect again in time for the next round, or now if that is near.
                slot.retryAt = max(now + renewalLead, round) - renewalLead
            } else {
                slot.sent = false
                slot.error = message
                slot.retryAt = Self.after(now, UInt64(min(30, 1 << slot.retries)) * Self.second)
                slot.retries = min(slot.retries + 1, 5)
            }
        }
        drive()
    }

    /// Sends the due batch. A round within the limit is one batch; the batches of
    /// a larger one are spread over its period, at most one second apart so that
    /// the association stays in use. After a late batch the next ones follow at up
    /// to twice the pace instead of in one burst; the last tenth absorbs the rest.
    private func sendBatch(_ slot: Slot, to targets: [Socks5UDPClient.Address], every interval: UInt64,
                           generation: UInt64) {
        guard let client = slot.client, client.isReady, !slot.blocked else { return }
        let start = DispatchTime.now().uptimeNanoseconds
        if slot.cursor == nil, slot.nextRound.map({ start >= $0 }) ?? true {
            // This association has outlived the pause after which the last one ended.
            if let usedAt = slot.usedAt, start - usedAt > slot.idleEnd { slot.idleEnd = 0 }
            slot.cursor = 0
            slot.batchAt = start
            slot.roundFailed = false
            slot.nextRound = Self.next(slot.nextRound ?? start, every: interval, after: start)
        }
        guard var cursor = slot.cursor, start >= slot.batchAt else { return }
        let end = min(targets.count, (cursor / Self.batchLimit + 1) * Self.batchLimit)
        while cursor < end {
            switch client.send(to: targets[cursor], payload: Self.payload, generation: generation) {
            case .sent:
                if sentCount < .max { sentCount += 1 }
                slot.sent = true
            case .dropped(let code):
                slot.roundFailed = true
                slot.error = "UDP send error \(code); continuing at the configured period"
            case .blocked:
                slot.blocked = true
                return
            case .closed:
                return
            }
            cursor += 1
            slot.cursor = cursor
        }
        let now = DispatchTime.now().uptimeNanoseconds
        slot.usedAt = now
        if cursor < targets.count {
            let batches = UInt64((targets.count - 1) / Self.batchLimit + 1)
            let pause = min(Self.second, interval / 10 * 9 / batches)
            slot.batchAt = max(Self.after(slot.batchAt, pause), Self.after(start, pause / 2))
        } else {
            slot.cursor = nil
            if !slot.roundFailed { slot.error = nil }
            // A round that outlasted its period does not start the next one late.
            slot.nextRound = Self.next(slot.nextRound ?? now, every: interval, after: now)
        }
    }

    private func showProgress() {
        if let error = slots.compactMap(\.error).first {
            show(error)
        } else if slots.contains(where: \.sent) {
            show("Sending UDP Echo")
        } else if slots.contains(where: \.isPrepared) {
            show("UDP Echo ready")
        } else {
            show("Connecting to SOCKS5 server")
        }
    }

    private func show(_ text: String) {
        guard let current, admission.isCurrent(current.generation) else { return }
        let value = State(generation: current.generation, text: text, sentCount: sentCount)
        guard shown != value else { countPublicationAt = nil; return }
        let now = DispatchTime.now().uptimeNanoseconds
        // Batch count-only UI updates on the existing timer, independently of
        // send cadence. Intent/state changes publish immediately, including Off.
        if let shown, shown.generation == value.generation, shown.text == text, now < publishAfter {
            countPublicationAt = publishAfter
            return
        }
        countPublicationAt = nil
        publishAfter = Self.after(now, Self.second / 2)
        shown = value
        onState(value)
    }

    private func armTimer() {
        guard let current, admission.permits(current.generation), plan != nil else {
            timer.schedule(deadline: .distantFuture)
            return
        }
        var deadline = prepareAt
        func include(_ value: UInt64?) {
            if let value { deadline = min(deadline ?? value, value) }
        }
        include(countPublicationAt)
        // A blocked round is driven by readiness, not by repeated wakeups.
        let now = DispatchTime.now().uptimeNanoseconds
        for slot in slots {
            include(slot.retryAt)
            include(slot.client?.setupDeadline)
            include(renewal(of: slot, now: now))
            guard slot.client?.isReady == true, !slot.blocked else { continue }
            include(slot.cursor == nil ? slot.nextRound : slot.batchAt)
        }
        if let deadline {
            timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline), leeway: .milliseconds(1))
        } else {
            timer.schedule(deadline: .distantFuture)
        }
    }

    /// The first time after `now` on the grid that `round` and the period define.
    private static func next(_ round: UInt64, every interval: UInt64, after now: UInt64) -> UInt64 {
        round > now ? round : after(round, ((now - round) / interval + 1) * interval)
    }

    private static func after(_ now: UInt64, _ duration: UInt64) -> UInt64 {
        let (value, overflow) = now.addingReportingOverflow(duration)
        return overflow ? UInt64.max : value
    }
}
