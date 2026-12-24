import XCTest

/// The installed app shows its icon on the home screen. The image itself is checked in the package.
final class AppIconUITests: XCTestCase {
    @MainActor func testHomeScreenIcon() {
        XCUIApplication().launch()
        XCUIDevice.shared.press(.home)
        // iOS returns to the page with the icon of the app that closes.
        let icon = XCUIApplication(bundleIdentifier: "com.apple.springboard").icons["Socks5"].firstMatch
        XCTAssertTrue(waitUntil { icon.exists && icon.isHittable })
        capture("home-screen")
        capture("icon", icon.screenshot())
    }
}
