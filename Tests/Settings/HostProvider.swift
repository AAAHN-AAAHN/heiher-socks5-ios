import Foundation

// Linux has no document provider and no security scope. A test can replace the answer.
#if os(Linux)
enum Provider {
    typealias Answer = (URL, UnsafeMutablePointer<NSError?>?, (URL) -> Void) -> Void
    nonisolated(unsafe) static var answer: Answer = { url, _, read in read(url) }
    nonisolated(unsafe) static var grantsScope = true
    nonisolated(unsafe) static var scopes: [String] = []
}
final class NSFileCoordinator {
    init(filePresenter: Any?) {}
    func coordinate(readingItemAt url: URL, options: [Int], error: UnsafeMutablePointer<NSError?>?,
                    byAccessor read: (URL) -> Void) {
        Provider.answer(url, error, read)
    }
}
extension URL {
    func startAccessingSecurityScopedResource() -> Bool {
        Provider.scopes.append("start " + lastPathComponent)
        return Provider.grantsScope
    }
    func stopAccessingSecurityScopedResource() { Provider.scopes.append("stop " + lastPathComponent) }
}
#endif
