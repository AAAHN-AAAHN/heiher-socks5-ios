import Foundation

/// Compares complete snapshots to notice a player that reports playback but stands
/// still. Values only; no AV objects live here.
struct PlaybackProgressMonitor {
    enum Health: Sendable {
        case progressObserved, reportedPlaying, suspectedStall, inconclusive

        /// An undecided comparison is not a fault: the system still reports playback.
        var text: String {
            switch self {
            case .progressObserved: return "Playback position advancing"
            case .reportedPlaying, .inconclusive: return "Playback reported by the system"
            case .suspectedStall: return "Playback progress is suspect"
            }
        }
    }

    struct Sample: Sendable {
        let generation: UInt64
        let epoch: UInt64
        let playing: Bool
        let configured: Bool
        let position: Double
        let deviceTime: Double
        let duration: Double
        let rate: Double
        let startedAt: Double
        let finishedAt: Double
        let bufferDuration: Double
    }

    struct Assessment: Sendable {
        let health: Health
        let nextDelay: Double
        let mayRebuild: Bool
    }

    private static let interval = 0.5
    private static let stillLimit = 3.0
    private static let probes = [0.017, 0.048, 0.091] // After the first sample of a window.
    private static let rebuildSpacing = 30.0

    private var still: [Sample] = [] // The newest samples, at most 8, at one position.
    private var stillSince = 0.0 // Also moved to each probe window, which are as far apart.
    private var windowStart: Double?
    private var stillWindows = 0
    private var health = Health.reportedPlaying
    private var rebuilt = false
    private var rebuiltAt = -Double.infinity

    /// Starts a new observation. The rebuild budget belongs to the episode instead.
    mutating func reset() {
        still.removeAll(keepingCapacity: true)
        windowStart = nil
        stillWindows = 0
        health = .reportedPlaying
    }

    mutating func knownFailure() {
        rebuilt = false
        reset()
    }

    private func valid(_ s: Sample) -> Bool {
        [s.position, s.deviceTime, s.duration, s.rate, s.startedAt, s.finishedAt, s.bufferDuration]
            .allSatisfy { $0.isFinite && $0 >= 0 }
            && s.playing && s.configured && s.duration > 0 && s.rate > 0 && s.position <= s.duration
            && s.finishedAt >= s.startedAt && s.finishedAt - s.startedAt <= 0.1
    }

    private func comparable(_ a: Sample, _ b: Sample) -> Bool {
        let host = b.finishedAt - a.finishedAt
        let device = b.deviceTime - a.deviceTime
        let tolerance = max(0.01, max(a.bufferDuration, b.bufferDuration) * 4)
            + (a.finishedAt - a.startedAt) + (b.finishedAt - b.startedAt)
        return a.generation == b.generation && a.epoch == b.epoch
            && abs(a.duration - b.duration) < 0.000001 && a.rate == b.rate
            && b.startedAt >= a.finishedAt && host <= 1
            // The device clock follows the host clock, or stands still without a running player.
            && device >= 0 && (device == 0 || abs(device - host) <= tolerance)
    }

    /// Whether healthy playback can explain the same position in every sample. A player may
    /// report it continuously or once per I/O buffer, and a loop comes back to each position.
    private func explained() -> Bool {
        guard let first = still.first else { return true }
        let elapsed = still.map { ($0.finishedAt - first.finishedAt) * first.rate }
        let buffer = still.map(\.bufferDuration).max()! * first.rate
        let tolerance = still.map { $0.finishedAt - $0.startedAt }.max()! * first.rate + 0.00025
        func returns(_ advance: Double) -> Bool {
            abs(advance.remainder(dividingBy: first.duration)) <= tolerance
        }
        if elapsed.allSatisfy(returns) { return true }
        guard buffer > 0 else { return false }
        // Only a buffer boundary at one of the samples changes how many buffers they span.
        return elapsed.contains { boundary in
            let phase = buffer - boundary.truncatingRemainder(dividingBy: buffer) + 0.000000001
            let start = (phase / buffer).rounded(.down)
            return elapsed.allSatisfy { returns((($0 + phase) / buffer).rounded(.down) * buffer - start * buffer) }
        }
    }

    mutating func inspect(_ s: Sample, speculativeRecoveryCertified: Bool = false) -> Assessment {
        guard valid(s) else {
            reset()
            return Assessment(health: .inconclusive, nextDelay: Self.interval, mayRebuild: false)
        }
        let now = s.finishedAt
        if let last = still.last {
            if !comparable(last, s) {
                reset()
                health = .inconclusive
            } else if s.position != last.position {
                knownFailure()
                health = .progressObserved
            }
        }
        if still.isEmpty { stillSince = now }
        if still.count == 8 { still.removeFirst() }
        still.append(s)
        if windowStart == nil && now - stillSince >= Self.stillLimit { windowStart = now }
        guard let start = windowStart else {
            return Assessment(health: health, nextDelay: Self.interval, mayRebuild: false)
        }
        if let next = Self.probes.first(where: { $0 > now - start + 0.001 }) {
            return Assessment(health: health, nextDelay: next - (now - start), mayRebuild: false)
        }
        windowStart = nil
        stillSince = start
        stillWindows = explained() ? 0 : stillWindows + 1
        health = stillWindows == 0 ? .inconclusive : stillWindows == 1 ? .reportedPlaying : .suspectedStall
        let rebuild = speculativeRecoveryCertified && health == .suspectedStall
            && !rebuilt && now - rebuiltAt >= Self.rebuildSpacing
        if rebuild {
            rebuilt = true
            rebuiltAt = now
        }
        return Assessment(health: health, nextDelay: Self.interval, mayRebuild: rebuild)
    }
}
