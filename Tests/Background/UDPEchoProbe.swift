import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Records the service's work and can stop it at one step until the test goes on.
private final class Trace: @unchecked Sendable {
    private let lock = NSLock()
    private var times = [UInt64](), bytes = [Int](), steps = [UInt64](), states = [[String: Any]]()
    /// The most TCP and UDP sockets that were open at one step or state, if they are counted.
    private var sockets = [0, 0]
    private let countsSockets: Bool
    private var stopAt = 0
    private let stopped = DispatchSemaphore(value: 0), resumed = DispatchSemaphore(value: 0)

    init(countsSockets: Bool) { self.countsSockets = countsSockets }

    private func countSockets() {
        guard countsSockets else { return }
        // After the standard streams a program gets the lowest free descriptors. SOCK_STREAM is 1, SOCK_DGRAM is 2.
        let types = (3..<Int32(64)).map { descriptor in
            var type: Int32 = 0, length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(descriptor, SOL_SOCKET, SO_TYPE, &type, &length)
            return type
        }
        for kind in 1...2 { sockets[kind - 1] = max(sockets[kind - 1], types.filter { $0 == kind }.count) }
    }

    /// A socket call with its bytes, negative if received, or a request for the server or statistics.
    func step(_ count: Int?) {
        lock.lock()
        let now = DispatchTime.now().uptimeNanoseconds
        if let count { times.append(now); bytes.append(count) } else { steps.append(now) }
        countSockets()
        let stops = stopAt == 1
        stopAt = max(0, stopAt - 1)
        lock.unlock()
        if stops {
            stopped.signal()
            resumed.wait()
        }
    }

    func state(_ value: PeriodicUDPEchoService.State) {
        lock.lock()
        defer { lock.unlock() }
        states.append(["at": DispatchTime.now().uptimeNanoseconds, "text": value.text, "count": value.sentCount])
        countSockets()
    }

    func stop(at step: Int) { lock.lock(); stopAt = step; lock.unlock() }
    func hasStopped() -> Bool { stopped.wait(timeout: .now() + 5) == .success }
    func resume() { resumed.signal() }

    /// Everything since the previous call.
    func take() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let result: [String: Any] = ["at": times, "bytes": bytes, "steps": steps, "states": states, "sockets": sockets]
        times.removeAll(keepingCapacity: true)
        bytes.removeAll(keepingCapacity: true)
        steps.removeAll(keepingCapacity: true)
        states.removeAll(keepingCapacity: true)
        return result
    }
}

/// Runs the production service on one command per line and answers each with what happened since the last.
@main
private struct UDPEchoProbe {
    static func main() throws {
        let option = CommandLine.arguments.dropFirst().first
        let trace = Trace(countsSockets: option == "sockets")
        let service = PeriodicUDPEchoService(prepareObserver: {
            trace.step(nil)
            switch option {
            case "no-statistics": return nil
            case "no-record": return { _, _, _ in }
            default: return { _, count, sent in trace.step(sent ? count : -count) }
            }
        }, onState: { trace.state($0) })
        var settings = PeriodicUDPEchoSettings()
        while let line = readLine() {
            let words = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            var answer = [String: Any]()
            switch words[0] {
            case "server":
                let address = Socks5UDPClient.Address(host: words[1], port: UInt16(words[2])!)!
                let credentials = words.count == 5 ?
                    Socks5UDPClient.Credentials(username: words[3], password: words[4]) : nil
                service.setServer(resolve: {
                    trace.step(nil)
                    return .init(server: address, credentials: credentials)
                }, runID: UUID())
            case "no-listener":
                service.setServer(resolve: { trace.step(nil); return nil }, runID: UUID())
            case "no-server": service.setServer(resolve: nil, runID: nil)
            case "on":
                settings = .init(enabled: true, destinations: words[2], period: words[1])
                service.update(settings)
            case "off":
                settings.enabled = false
                service.update(settings)
            case "stop-at": trace.stop(at: Int(words[1])!)
            case "stopped": answer["stopped"] = trace.hasStopped()
            case "resume": trace.resume()
            case "take": break
            case "resources":
                answer["descriptors"] = (0..<getdtablesize()).filter { fcntl($0, F_GETFD) >= 0 }.count
                answer["memory"] = try memory()
            case "processor": answer["processor"] = processorTime()
            default: preconditionFailure("Unknown command: " + line)
            }
            answer.merge(trace.take()) { value, _ in value }
            answer["done"] = DispatchTime.now().uptimeNanoseconds
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: answer) + Data([10]))
        }
    }

    private static func usage() -> rusage {
        var usage = rusage()
        #if canImport(Darwin)
        getrusage(RUSAGE_SELF, &usage)
        #else
        getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
        #endif
        return usage
    }

    /// The largest amount of memory that this program has used, in bytes.
    private static func memory() throws -> Int {
        #if canImport(Darwin)
        return usage().ru_maxrss
        #else
        // On Linux that value is at least the one of the process that started the program.
        let lines = try String(contentsOfFile: "/proc/self/status", encoding: .utf8).split(separator: "\n")
        return Int(lines.first { $0.hasPrefix("VmHWM:") }!.split(separator: " ")[1])! * 1024
        #endif
    }

    /// Seconds that the processor has worked for the process.
    private static func processorTime() -> Double {
        let usage = usage()
        return [usage.ru_utime, usage.ru_stime].reduce(0) { $0 + Double($1.tv_sec) + Double($1.tv_usec) / 1e6 }
    }
}
