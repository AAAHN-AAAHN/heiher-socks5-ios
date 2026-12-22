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
            let old = shownText
            if !old.isEmpty { typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count)) }
            guard shows("") else { continue }
            typeText(text)
            if shows(text) { return }
        } while Date() < end
        XCTFail("The field shows '\(shownText)' instead of '\(text)'", file: file, line: line)
    }

    /// An empty field has its placeholder as value.
    @MainActor private var shownText: String {
        let text = value as? String ?? ""
        return text == placeholderValue ? "" : text
    }

    /// Typing can return before the app has handled the keys.
    @MainActor private func shows(_ text: String) -> Bool {
        let end = Date().addingTimeInterval(5)
        repeat {
            if shownText == text { return true }
            Thread.sleep(forTimeInterval: 0.1)
        } while Date() < end
        return false
    }
}
