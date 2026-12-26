import Darwin
import UIKit
import XCTest

// ui_tests.py compiles this file together with each UI test file.

/// Repeats a check until it holds. A tap or typing returns before the app has handled it, and on a busy
/// machine a single query of the Simulator can take half a minute, so the limit only ends a hanging test.
func waitUntil(_ seconds: TimeInterval = 90, _ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    repeat {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.05)
    } while Date() < end
    return false
}

/// Whether the app's server answers a SOCKS5 greeting. The text Running alone does not prove a listener.
func serverAnswers(_ host: String = "127.0.0.1") -> Bool { greetingProblem(host) == nil }

/// A stopped listener must refuse a TCP connection, not merely fail a SOCKS5 greeting.
func serverRefuses(_ host: String = "127.0.0.1", file: StaticString = #filePath, line: UInt = #line) -> Bool {
    do {
        _ = try ask(host, port: 1080, [], limit: 0)
        return false
    } catch let failure as NoAnswer where failure.step == "connect" && failure.code == ECONNREFUSED {
        return true
    } catch {
        XCTFail("Unexpected listener probe error on \(host): \(error)", file: file, line: line)
        return false
    }
}

/// Why a greeting gets no right answer, or nil.
private func greetingProblem(_ host: String) -> String? {
    do {
        let reply = try ask(host, port: 1080, [5, 1, 0], limit: 2)
        return reply == [5, 0] ? nil : "\(host) reply: \(reply)"
    } catch {
        return "\(host) \(error)"
    }
}

/// The step that failed and its reason.
struct NoAnswer: Error, CustomStringConvertible {
    let description: String
    let step: String
    let code: Int32
    init(_ step: String) {
        let code = errno
        self.step = step
        self.code = code
        description = "\(step): \(String(cString: strerror(code)))"
    }
}

/// Sends a request to a TCP port of this computer, whose network the Simulator shares, and returns up to
/// `limit` bytes of the answer.
func ask(_ host: String = "127.0.0.1", port: UInt16, _ request: [UInt8], limit: Int, seconds: Int = 5) throws -> [UInt8] {
    var hints = addrinfo()
    hints.ai_flags = AI_NUMERICHOST
    hints.ai_socktype = SOCK_STREAM
    var found: UnsafeMutablePointer<addrinfo>?
    getaddrinfo(host, String(port), &hints, &found)
    let address = try XCTUnwrap(found?.pointee, "\(host) must be a numeric address")
    defer { freeaddrinfo(found) }
    let client = socket(address.ai_family, SOCK_STREAM, 0)
    guard client >= 0 else { throw NoAnswer("socket") }
    defer { close(client) }
    var noSignal: Int32 = 1, wait = timeval(tv_sec: seconds, tv_usec: 0)
    guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0,
          setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout.size(ofValue: wait))) == 0 else {
        throw NoAnswer("setsockopt")
    }
    guard connect(client, address.ai_addr, address.ai_addrlen) == 0 else { throw NoAnswer("connect") }
    if !request.isEmpty {
        guard send(client, request, request.count, 0) == request.count else { throw NoAnswer("send") }
    }
    var answer = [UInt8](), part = [UInt8](repeating: 0, count: limit)
    while answer.count < limit {
        let count = recv(client, &part, limit - answer.count, 0)
        guard count >= 0 else { throw NoAnswer("reply") }
        if count == 0 { break }
        answer += part.prefix(count)
    }
    return answer
}

extension XCTestCase {
    /// Adds a picture of the screen to the results.
    @MainActor func capture(_ name: String, _ picture: XCUIScreenshot? = nil) {
        let attachment = XCTAttachment(screenshot: picture ?? XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Requires an answer at every address. A failure tells what the greetings met and what the app shows.
    @MainActor func expectServer(on hosts: [String] = ["127.0.0.1"], in app: XCUIApplication, _ rule: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        var met: [String] = []
        let answered = waitUntil {
            let problems = hosts.compactMap(greetingProblem).joined(separator: ", ")
            if met.last != problems { met.append(problems) }
            return problems.isEmpty
        }
        if answered { return }
        continueAfterFailure = true
        let tab = app.tab("Server")
        if tab.exists && tab.isHittable { tab.tap() }
        capture("server-without-answer")
        let texts = app.staticTexts.allElementsBoundByIndex.map { $0.label }
        continueAfterFailure = false
        XCTFail("\(rule). The greetings met \(met.joined(separator: "; then ")). The app shows \(texts)", file: file, line: line)
    }
}

extension XCUIApplication {
    /// The button of a tab. An iPad shows its tabs at the top, outside of a tab bar.
    @MainActor func tab(_ name: String) -> XCUIElement {
        let button = tabBars.buttons[name]
        return button.exists ? button : buttons[name].firstMatch
    }
}

extension XCUIElement {
    /// Taps until the tap has its effect.
    ///
    /// A tap of a test is so short that a control ignores it when iOS delivers its start late. That
    /// happens to the first tap on a switch of a new process, also in an app with only this switch.
    @MainActor func tap(until done: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<3 {
            tap()
            // The last check starts after the limit, because the first one can take as long on a busy machine.
            if waitUntil(30, done) || done() { return }
        }
        XCTFail("No effect of \(self)", file: file, line: line)
    }

    /// Whether this element or one inside it has the keyboard focus. Without it typing ends the test, but
    /// XCTest has no public name for it.
    @MainActor var acceptsTyping: Bool {
        func focused(_ element: XCUIElementSnapshot) -> Bool {
            (element as? NSObject)?.value(forKey: "hasKeyboardFocus") as? Bool == true || element.children.contains { focused($0) }
        }
        return (try? snapshot()).map { focused($0) } ?? false
    }

    /// Replaces the text of a visible field and requires the new text in it.
    ///
    /// A tap puts the caret at the nearest end of a word, so it goes to the end of the text. A busy
    /// Simulator loses some of many equal keys, so only the empty field shows that the old text is gone.
    @MainActor func enter(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(60)
        repeat {
            coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.8)).tap()
            // The Simulator can lose the tap too.
            guard waitUntil(10, { acceptsTyping }) else { continue }
            _ = XCUIApplication().keyboards.firstMatch.waitForExistence(timeout: 10)
            let old = value as? String ?? ""
            if !old.isEmpty { typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count)) }
            // The value of an empty field is its placeholder.
            guard shows({ $0.isEmpty || $0 == placeholderValue }) else { continue }
            typeText(text)
            if shows({ $0 == text }) { return }
        } while Date() < end
        XCTFail("The field shows '\(value ?? "nothing")' instead of '\(text)'", file: file, line: line)
    }

    /// The old text can remain only because a key was lost, so typing is repeated after a few seconds.
    @MainActor private func shows(_ wanted: (String) -> Bool) -> Bool {
        waitUntil(5) { wanted(value as? String ?? "") }
    }
}
