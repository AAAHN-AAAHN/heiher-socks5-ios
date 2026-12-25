import Foundation

// The monitor alone, with a simulated clock: a healthy player is never doubted, whatever
// its buffer, phase and timer delays, and one that stands still is reported in time.

private typealias Monitor = PlaybackProgressMonitor
private let loop = 0.05

/// Common I/O buffers: 256 to 4096 frames at 44.1, 48, 24, 16 and 8 kHz, and round durations.
private let buffers: [Double] = {
    let frames = [44100.0, 48000, 24000, 16000, 8000].flatMap { rate in [256.0, 512, 1024, 2048, 4096].map { $0 / rate } }
    return frames.filter { $0 <= 0.26 } + [0.005, 0.01, 0.02, 0.03, 0.04]
}()

/// Repeatable timer delays, mostly below 2 ms and sometimes much longer.
private struct Delays {
    var state: UInt64
    var none = false
    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        let value = Double(state >> 40) / Double(1 << 24)
        return none ? 0 : state >> 60 == 0 ? value * 0.04 : value * 0.002
    }
}

private struct Run {
    var buffer = 0.0213
    var rate = 1.0
    var step: Double? // Reports its position once per step, else continuously.
    var phase = 0.0
    var still: ClosedRange<Double>? // Stands still during this time.
    var clock = true
    var certified = false
    var delays = Delays(state: 1)
    var time = 100.0
    var monitor = Monitor()
    var seen: [(at: Double, delay: Double, result: Monitor.Assessment)] = []

    func sample(_ time: Double) -> Monitor.Sample {
        let stopped = still?.contains(time) == true
        let elapsed = (stopped ? still!.lowerBound : time) - 100 + phase
        let position = (step.map { (elapsed / $0).rounded(.down) * $0 } ?? elapsed) * rate
        return .init(generation: 1, epoch: 0, playing: true, configured: true,
                     position: position.truncatingRemainder(dividingBy: loop), deviceTime: stopped && !clock ? 0 : time,
                     duration: loop, rate: rate, startedAt: time - 0.0001, finishedAt: time, bufferDuration: buffer)
    }
    mutating func play(for seconds: Double) {
        let end = time + seconds
        while time < end {
            let result = monitor.inspect(sample(time), speculativeRecoveryCertified: certified)
            seen.append((time, result.nextDelay, result))
            time += result.nextDelay + delays.next()
        }
    }
    var doubted: Bool { seen.contains { $0.result.health == .suspectedStall || $0.result.mayRebuild } }
}

let progressCases: [String: AudioCase] = [
    "healthy": {
        var runs = 0
        for buffer in buffers + [loop, 2 * loop, 3 * loop, 0.025] {
            for (reported, rate) in [(nil, 1), (buffer, 1), (buffer, 2)] as [(Double?, Double)] {
                for phase in stride(from: 0, to: buffer, by: buffer / 11) {
                    var run = Run(buffer: buffer, rate: rate, step: reported, phase: phase, certified: true)
                    run.delays.state = UInt64(runs + 1)
                    run.play(for: 60)
                    runs += 1
                    check(!run.doubted, "HEALTHY_PLAYBACK_DOUBTED", "buffer \(buffer) rate \(rate) step \(String(describing: reported)) phase \(phase)")
                    check(run.seen.allSatisfy { $0.result.health.text.hasPrefix("Playback") && !$0.result.health.text.contains("cannot") },
                          "HEALTHY_PLAYBACK_SHOWN_AS_UNCONFIRMED")
                }
            }
        }
        check(runs > 500, "FIXTURE_RUNS")
    },
    "aliased": {
        // Exactly ten loops between two checks: only the closer probes show the movement.
        var run = Run(certified: true)
        for _ in 0..<2000 {
            let result = run.monitor.inspect(run.sample(run.time), speculativeRecoveryCertified: true)
            check(result.health != .suspectedStall && !result.mayRebuild, "ALIASED_PLAYBACK_DOUBTED")
            run.time += result.nextDelay
        }
    },
    "still": {
        for buffer in buffers {
            for (reported, clock) in [(nil, true), (buffer, true), (nil, false), (buffer, false)] as [(Double?, Bool)] {
                var run = Run(buffer: buffer, step: reported, clock: clock)
                run.play(for: 5)
                let stopped = run.time
                run.still = stopped...(stopped + 40)
                run.play(for: 40)
                let report = run.seen.first { $0.result.health == .suspectedStall }
                check(report.map { $0.at - stopped < 9 } == true, "STILL_PLAYER_NOT_REPORTED", "buffer \(buffer) step \(String(describing: reported)) clock \(clock)")
                check(report!.at - stopped >= 6, "REPORTED_BEFORE_TWO_WINDOWS")
                check(run.seen.drop { $0.at < report!.at }.allSatisfy { $0.at > stopped + 40 || $0.result.health == .suspectedStall }, "REPORT_WITHDRAWN")
                check(!run.seen.contains { $0.result.mayRebuild }, "SUSPICION_ALONE_ALLOWED_A_REBUILD")
                run.play(for: 5)
                check(run.seen.last!.result.health == .progressObserved, "RESUMED_PROGRESS_NOT_SEEN")
            }
        }
    },
    "undecidable": {
        // Whole loops per buffer look the same as a standstill, so nothing is claimed.
        for (buffer, rate) in [(loop, 1.0), (2 * loop, 1), (3 * loop, 1), (loop / 2, 2)] {
            var run = Run(buffer: buffer, rate: rate, certified: true)
            run.still = 100...1000
            run.play(for: 60)
            check(!run.doubted && run.seen.contains { $0.result.health == .inconclusive }, "UNDECIDABLE_POSITION_WAS_JUDGED")
        }
        // So do looks that come whole loops apart by chance.
        var run = Run(still: 100...1000)
        for _ in 0..<40 {
            let result = run.monitor.inspect(run.sample(run.time))
            check(result.health != .suspectedStall, "WHOLE_LOOPS_APART_WERE_JUDGED")
            run.time += result.nextDelay < 0.5 ? loop : 0.5
        }
    },
    "windows": {
        // At most four samples 0, 17, 48 and 91 ms after the start, and a window every 3 s.
        var run = Run(still: 100...1000, delays: Delays(state: 1, none: true))
        run.play(for: 30)
        let probes = run.seen.filter { $0.delay < 0.5 }
        let starts = run.seen.indices.filter { run.seen[$0].delay < 0.5 && ($0 == 0 || run.seen[$0 - 1].delay == 0.5) }.map { run.seen[$0].at }
        check(!starts.isEmpty && probes.count == 3 * starts.count, "WINDOW_SIZE", "\(probes.count) probes in \(starts.count) windows")
        check(starts[0] - 100 >= 3 && zip(starts, starts.dropFirst()).allSatisfy { $1 - $0 >= 3 }, "WINDOWS_TOO_CLOSE")
        let first = run.seen.filter { $0.at >= starts[0] }.prefix(4).map { $0.at - starts[0] }
        check(zip(first, [0, 0.017, 0.048, 0.091]).allSatisfy { abs($0 - $1) < 0.003 }, "PROBE_TIMES", "\(first)")
        let kept = Mirror(reflecting: run.monitor).children.first { $0.label == "still" }?.value as? [Monitor.Sample]
        check(kept.map { (1...8).contains($0.count) } == true, "SAMPLES_PILE_UP", "\(kept?.count ?? -1)")
    },
    "rebuild-budget": {
        // Permitted: once per episode and 30 s apart. A new episode needs progress in between.
        var run = Run(certified: true)
        run.play(for: 5)
        run.still = run.time...(run.time + 60)
        run.play(for: 60)
        let first = run.seen.filter { $0.result.mayRebuild }
        check(first.count == 1, "MORE_THAN_ONE_REBUILD_PER_EPISODE", "\(first.count)")
        run.play(for: 2)
        run.still = run.time...(run.time + 20)
        run.play(for: 20)
        run.play(for: 2)
        run.still = run.time...(run.time + 60)
        run.play(for: 60)
        let rebuilds = run.seen.filter { $0.result.mayRebuild }.map(\.at)
        check(rebuilds.count == 3 && zip(rebuilds, rebuilds.dropFirst()).allSatisfy { $1 - $0 >= 30 }, "REBUILDS_TOO_CLOSE", "\(rebuilds)")
        // A clear failure ends the episode, but not the distance.
        run.monitor.knownFailure()
        run.play(for: 20)
        check(run.seen.filter { $0.result.mayRebuild }.count == 3, "REBUILDS_TOO_CLOSE")
    },
    "unusable-samples": {
        // Nothing is concluded across a new player, a jump of a clock, a gap or odd values.
        let run = Run()
        let base = run.sample(100)
        func changed(_ time: Double, position: Double? = nil, clock: Double? = nil, duration: Double = loop, rate: Double = 1, started: Double? = nil,
                     generation: UInt64 = 1, epoch: UInt64 = 0, playing: Bool = true, configured: Bool = true) -> Monitor.Sample {
            .init(generation: generation, epoch: epoch, playing: playing, configured: configured, position: position ?? 0.03,
                  deviceTime: clock ?? time, duration: duration, rate: rate, startedAt: started ?? time, finishedAt: time, bufferDuration: 0.0213)
        }
        let odd: [(String, Monitor.Sample)] = [
            ("generation", changed(100.5, generation: 2)), ("epoch", changed(100.5, epoch: 1)),
            ("clock forward", changed(100.5, clock: 107)), ("clock backward", changed(100.5, clock: 3)),
            ("gap", changed(102)), ("overlap", changed(100.5, started: 99.9)), ("slow read", changed(100.5, started: 100.2)),
            ("position NaN", changed(100.5, position: .nan)), ("position outside", changed(100.5, position: 0.2)),
            ("negative position", changed(100.5, position: -0.01)), ("clock infinite", changed(100.5, clock: .infinity)),
            ("no duration", changed(100.5, duration: 0)), ("other duration", changed(100.5, duration: 0.06)),
            ("no rate", changed(100.5, rate: 0)), ("other rate", changed(100.5, rate: 2)),
            ("not playing", changed(100.5, playing: false)), ("not configured", changed(100.5, configured: false))
        ]
        for (name, sample) in odd {
            var monitor = Monitor()
            _ = monitor.inspect(base)
            let result = monitor.inspect(sample, speculativeRecoveryCertified: true)
            check(result.health == .inconclusive && !result.mayRebuild && result.nextDelay == 0.5, "UNUSABLE_SAMPLE_WAS_JUDGED", name)
        }
        var monitor = Monitor()
        _ = monitor.inspect(base)
        check(monitor.inspect(changed(100.5)).health == .progressObserved, "USABLE_SAMPLE_WAS_REJECTED")
    }
]
