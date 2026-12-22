import XCTest

/// The installed app shows its icon on the home screen. The image itself is checked in the package.
final class AppIconUITests: XCTestCase {
    @MainActor func testHomeScreenIcon() {
        XCUIApplication().launch()
        XCUIDevice.shared.press(.home)
        let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let icon = home.icons["Socks5"].firstMatch
        XCTAssertTrue(icon.waitForExistence(timeout: 10))
        for _ in 0..<3 where !icon.isHittable { home.swipeLeft() }
        XCTAssertTrue(icon.isHittable)
        for (name, image) in [("home-screen", XCUIScreen.main.screenshot()), ("icon", icon.screenshot())] {
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
