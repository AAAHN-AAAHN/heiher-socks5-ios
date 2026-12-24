import Foundation

// A blocking engine double with stop-before-start support; not a network simulation.
enum EngineProbe {
    static let condition = NSCondition()
    nonisolated(unsafe) private static var stopped = false
    nonisolated(unsafe) private static var nextResult: Int32?
    nonisolated(unsafe) private static var active = 0
    nonisolated(unsafe) private static var maximumActive = 0
    nonisolated(unsafe) private static var configurations: [String] = []

    static var starts: Int { condition.withLock { configurations.count } }
    static var overlapped: Bool { condition.withLock { maximumActive > 1 } }
    static var lastConfiguration: String { condition.withLock { configurations.last ?? "" } }
    /// The next invocation returns this result by itself, as after a bind failure.
    static func failNext(_ result: Int32) { condition.withLock { nextResult = result } }

    static func run(_ configuration: String) -> Int32 {
        condition.withLock {
            configurations.append(configuration)
            active += 1
            maximumActive = max(maximumActive, active)
            defer { active -= 1 }
            if let result = nextResult { nextResult = nil; return result }
            while !stopped { condition.wait() }
            stopped = false
            return 0
        }
    }
    static func quit() { condition.withLock { stopped = true; condition.broadcast() } }
    static func prepare() {
        condition.withLock {
            precondition(active == 0, "Prepared while the previous invocation is active")
            stopped = false
        }
    }
}

func hev_socks5_server_main_from_str(_ value: String, _ count: UInt32) -> Int32 {
    precondition(Int(count) == value.utf8.count)
    return EngineProbe.run(value)
}
func hev_socks5_server_quit() { EngineProbe.quit() }
func hev_socks5_server_prepare() { EngineProbe.prepare() }
