import Foundation

// Linux has no document provider and no security scope. A test can replace the answer.
#if os(Linux)
enum Provider {
    typealias Answer = (URL, UnsafeMutablePointer<NSError?>?, (URL) -> Void) -> Void
    nonisolated(unsafe) static var answer: Answer = { url, _, read in read(url) }
    nonisolated(unsafe) static var grantsScope = true
    nonisolated(unsafe) static var scopes: [String] = []
    /// What happens just before a reader waits, and when it gives up its wait.
    nonisolated(unsafe) static var created: () -> Void = {}
    nonisolated(unsafe) static var cancelled: () -> Void = {}
}
final class NSFileCoordinator {
    init(filePresenter: Any?) { Provider.created() }
    func coordinate(readingItemAt url: URL, options: [Int], error: UnsafeMutablePointer<NSError?>?,
                    byAccessor read: (URL) -> Void) {
        Provider.answer(url, error, read)
    }
    func cancel() { Provider.cancelled() }
}
extension URL {
    func startAccessingSecurityScopedResource() -> Bool {
        Provider.scopes.append("start " + lastPathComponent)
        return Provider.grantsScope
    }
    func stopAccessingSecurityScopedResource() { Provider.scopes.append("stop " + lastPathComponent) }
}
#endif
