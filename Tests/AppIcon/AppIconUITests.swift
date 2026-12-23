import XCTest

/// The installed app shows its icon on the home screen. The image itself is checked in the package.
final class AppIconUITests: XCTestCase {
    @MainActor func testHomeScreenIcon() {
        XCUIApplication().launch()
        XCUIDevice.shared.press(.home)
        let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let icon = home.icons["Socks5"].firstMatch
        XCTAssertTrue(waitUntil { icon.exists })
        for _ in 0..<3 where !icon.isHittable { home.swipeLeft() }
        XCTAssertTrue(icon.isHittable)
        capture("home-screen")
        capture("icon", icon.screenshot())
    }
}
