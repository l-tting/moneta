import XCTest

/// Accounts management is reached through Home: My Accounts → See all pushes
/// the Accounts screen onto Home's stack (no tab of its own). Verifies the
/// pushed screen's navigation: back buttons, the add/edit sheets, the account
/// detail push and its history, and that Home's direct account rows still
/// open the detail. Creates nothing (sheets are cancelled).
final class AccountsNavigationUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    private func snapshot(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    private func back() { app.navigationBars.element(boundBy: 0).buttons.element(boundBy: 0).tap() }

    func testAccountsManagementFromHome() throws {
        XCTAssertTrue(app.staticTexts["Available to spend"].waitForExistence(timeout: 15))
        let seeAll = app.buttons["section.My Accounts"]
        for _ in 0..<6 where !(seeAll.exists && seeAll.isHittable) { app.swipeUp() }
        XCTAssertTrue(seeAll.isHittable, "My Accounts has See all")
        snapshot("1 home my accounts")

        // Home's own account rows still open the account detail directly.
        let homeRow = app.buttons.matching(NSPredicate(format: "label CONTAINS 'KES'")).firstMatch
        try XCTSkipUnless(homeRow.exists, "this user has no accounts")
        homeRow.tap()
        XCTAssertTrue(app.buttons["Account actions"].waitForExistence(timeout: 5), "account detail from Home row")
        back()
        XCTAssertTrue(seeAll.waitForExistence(timeout: 5), "back on Home")

        // See all pushes the management screen onto Home's stack.
        seeAll.tap()
        XCTAssertTrue(app.navigationBars["Accounts"].waitForExistence(timeout: 5), "Accounts pushed with a visible bar")
        XCTAssertTrue(app.tabBars.firstMatch.exists, "tab bar stays visible")
        let addAccount = app.buttons["Add account"]
        XCTAssertTrue(addAccount.exists)
        snapshot("2 accounts screen")

        // Add account sheet opens and cancels.
        addAccount.tap()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(addAccount.waitForExistence(timeout: 5))

        // An account row pushes the detail (balance + history) on the same stack.
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS '·'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), "grouped account rows")
        row.tap()
        let actions = app.buttons["Account actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 5), "account detail")
        snapshot("3 account detail")

        // Edit sheet opens from the detail and cancels; Archive is offered for active accounts.
        actions.tap()
        XCTAssertTrue(app.buttons["Edit"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Archive"].exists || app.buttons["Unarchive"].exists)
        app.buttons["Edit"].tap()
        XCTAssertTrue(app.navigationBars["Edit account"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(actions.waitForExistence(timeout: 5))

        // Back to Accounts, then back to Home.
        back()
        XCTAssertTrue(app.navigationBars["Accounts"].waitForExistence(timeout: 5), "back to Accounts")
        back()
        XCTAssertTrue(app.staticTexts["Available to spend"].waitForExistence(timeout: 5) || seeAll.waitForExistence(timeout: 5),
                      "back on Home")
        XCTAssertFalse(app.navigationBars["Accounts"].exists)
    }
}
