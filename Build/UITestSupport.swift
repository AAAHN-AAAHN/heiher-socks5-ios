import UIKit
import XCTest

// ui_tests.py compiles this file together with each UI test file.

extension XCUIElement {
    /// Replaces the text of a visible field and requires the new text in it.
    ///
    /// A tap puts the caret at the nearest end of a word, so it goes to the end of the text. A busy
    /// Simulator loses some of many equal keys, so only the empty field shows that the old text is gone.
    @MainActor func enter(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(60)
        repeat {
            coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.8)).tap()
            // Without the focus, typing ends the test.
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

    /// Typing can return before the app has handled the keys.
    @MainActor private func shows(_ wanted: (String) -> Bool) -> Bool {
        let end = Date().addingTimeInterval(5)
        repeat {
            if wanted(value as? String ?? "") { return true }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < end
        return false
    }
}
