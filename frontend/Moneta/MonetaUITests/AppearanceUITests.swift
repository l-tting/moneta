import XCTest

/// Dark appearance of the redesigned screens, forced for this app only
/// (`-MonetaAppearance dark`; the simulator's setting is untouched).
/// Screenshots for review; read-only (creates nothing).
final class AppearanceUITests: XCTestCase {
    func testDarkScreens() {
        let app = XCUIApplication()
        app.launchArguments += ["-MonetaAppearance", "dark"]
        app.launch()
        func snap(_ n: String) { let a = XCTAttachment(screenshot: app.screenshot()); a.name = n; a.lifetime = .keepAlways; add(a) }
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Available to spend"].waitForExistence(timeout: 10))
        snap("dark home")
        app.swipeUp(); snap("dark home scrolled"); app.swipeDown()
        app.buttons["Add expense"].tap()
        XCTAssertTrue(app.navigationBars["Add expense"].waitForExistence(timeout: 5))
        snap("dark add expense")
        app.navigationBars["Add expense"].buttons.element(boundBy: 0).tap()
        tabs.buttons["Cashflow"].tap()
        XCTAssertTrue(app.buttons["Add expense"].waitForExistence(timeout: 5))
        snap("dark cashflow")
        app.swipeUp(); snap("dark cashflow scrolled")
        tabs.buttons["Wealth"].tap()
        XCTAssertTrue(app.staticTexts["Investments"].waitForExistence(timeout: 10))
        snap("dark wealth")
        app.swipeUp(); app.swipeUp(); snap("dark wealth scrolled")
    }
}
