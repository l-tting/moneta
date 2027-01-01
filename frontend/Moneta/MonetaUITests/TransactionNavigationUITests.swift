import XCTest

/// Income, Expense and Transfer open full screen on the tab's own stack:
/// the tab bar is hidden, dragging down does not dismiss, the back arrow
/// returns, and the previous screen keeps its state. Creates nothing.
final class TransactionNavigationUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    private func snapshot(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    /// Opens a form, checks it is full screen and survives a downward drag,
    /// then goes back with the arrow.
    private func openAndReturn(_ button: String, title: String, snapshotName: String) {
        app.buttons[button].tap()
        let bar = app.navigationBars[title]
        XCTAssertTrue(bar.waitForExistence(timeout: 5), title)
        XCTAssertFalse(app.tabBars.firstMatch.isHittable, "full screen: tab bar hidden")
        XCTAssertFalse(app.buttons["Cancel"].exists, "back arrow, not a sheet's Cancel")
        snapshot(snapshotName)
        // A downward drag from the top of the form must not dismiss it.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
        XCTAssertTrue(bar.waitForExistence(timeout: 2), "drag down does not dismiss")
        bar.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 5), "back arrow returns")
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 5))
    }

    func testHomeFormsAreFullScreenPushes() {
        XCTAssertTrue(app.staticTexts["Available to spend"].waitForExistence(timeout: 15))
        openAndReturn("Add income", title: "Add income", snapshotName: "1 income full screen")
        openAndReturn("Add expense", title: "Add expense", snapshotName: "2 expense full screen")
        openAndReturn("Add transfer", title: "Transfer money", snapshotName: "3 transfer full screen")
        XCTAssertTrue(app.staticTexts["Available to spend"].exists, "back on Home")
    }

    func testCashflowKeepsItsStateAcrossTheForm() {
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15))
        tabs.buttons["Cashflow"].tap()
        XCTAssertTrue(app.buttons["Add expense"].waitForExistence(timeout: 5))
        // Browse to last month, open a form, come back: still last month.
        app.buttons["Previous month"].tap()
        let thisMonth = app.staticTexts["This month"]
        XCTAssertTrue(thisMonth.waitForNonExistence(timeout: 5))
        openAndReturn("Add expense", title: "Add expense", snapshotName: "4 cashflow expense")
        XCTAssertFalse(thisMonth.exists, "previous screen state kept (still last month)")
        snapshot("5 cashflow after back")

        // Expense form: One-off / Recurring in the same full-screen form.
        app.buttons["Add expense"].tap()
        XCTAssertTrue(app.navigationBars["Add expense"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Paid from"].exists)
        app.buttons["Category"].tap()
        XCTAssertTrue(app.navigationBars["Category"].waitForExistence(timeout: 5), "category bottom sheet")
        snapshot("6 category sheet")
        app.navigationBars["Category"].buttons["Cancel"].tap()
        app.buttons["Recurring"].tap()
        XCTAssertTrue(app.navigationBars["Recurring Expenses"].waitForExistence(timeout: 5))
        app.navigationBars["Recurring Expenses"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["Add expense"].waitForExistence(timeout: 5), "back on Cashflow")
    }
}
