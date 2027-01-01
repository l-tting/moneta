import XCTest

/// Drives the real app with taps: Activity → Recurring, expand/collapse a
/// card, Add recurring expense → the Add Expense form in Recurring mode →
/// Cancel → back on the list. Runs against the signed-in user's own data
/// (it creates nothing). Skips when the user has no recurring expense.
final class RecurringExpensesUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    /// Lets an expanded card finish loading its details before the next tap.
    private func settle() {
        _ = app.buttons["Edit"].waitForExistence(timeout: 5)
        Thread.sleep(forTimeInterval: 1)
    }

    private func snapshot(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    /// The recurring management screen stays reachable from Home's
    /// upcoming bills ("See all"), with its cards and Add button.
    func testUpcomingBillsOpensRecurringExpenses() throws {
        XCTAssertTrue(app.staticTexts["Available to spend"].waitForExistence(timeout: 15))
        let seeAll = app.buttons["section.Upcoming bills"]
        for _ in 0..<8 where !(seeAll.exists && seeAll.isHittable) { app.swipeUp() }
        try XCTSkipUnless(seeAll.exists, "no upcoming bills for this user")
        snapshot("1 home upcoming bills")
        seeAll.tap()
        XCTAssertTrue(app.staticTexts["Recurring Expenses"].waitForExistence(timeout: 5))
        let add = app.buttons["Add recurring expense"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        let first = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Due'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertLessThan(add.frame.maxY, first.frame.minY)
        first.tap()
        XCTAssertTrue(app.buttons["Remove"].waitForExistence(timeout: 5), "card expands")
        snapshot("2 recurring expenses from bills")
        settle()
        first.tap()
        XCTAssertTrue(app.buttons["Remove"].waitForNonExistence(timeout: 5), "card collapses")
        add.tap()
        XCTAssertTrue(app.navigationBars["New recurring expense"].waitForExistence(timeout: 5))
        app.navigationBars["New recurring expense"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(add.waitForExistence(timeout: 5))
    }

    /// The route the owner uses: Home → Expense → Recurring shows the
    /// Recurring Expenses list; Add shows the recurring fields; back returns.
    func testHomeExpenseRecurringShowsList() throws {
        let expense = app.buttons["Add expense"]
        XCTAssertTrue(expense.waitForExistence(timeout: 15), "Home's Expense button")
        expense.tap()
        XCTAssertTrue(app.navigationBars["Add expense"].waitForExistence(timeout: 5), "Add Expense opens on One-off")
        XCTAssertTrue(app.buttons["Paid from"].exists, "One-off shows Paid from")
        snapshot("A add expense, one-off")

        app.buttons["Recurring"].tap()
        XCTAssertTrue(app.navigationBars["Recurring Expenses"].waitForExistence(timeout: 5))
        let add = app.buttons["Add recurring expense"]
        XCTAssertTrue(add.waitForExistence(timeout: 5), "Add button at the top")
        let cards = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Due'"))
        let first = cards.firstMatch
        try XCTSkipUnless(first.waitForExistence(timeout: 10), "no recurring expenses for this user")
        XCTAssertLessThan(add.frame.maxY, first.frame.minY, "list is below the Add button")
        XCTAssertFalse(app.buttons["Remove"].exists, "all start collapsed")
        snapshot("B recurring list in the expense screen")

        first.tap()
        XCTAssertTrue(app.buttons["Remove"].waitForExistence(timeout: 5), "card expands")
        XCTAssertTrue(app.buttons["Edit"].exists)
        XCTAssertTrue(app.buttons["Remind me 7 days before"].exists)
        snapshot("C card expanded")
        settle()
        first.tap()
        XCTAssertTrue(app.buttons["Remove"].waitForNonExistence(timeout: 5), "card collapses")

        add.tap()
        XCTAssertTrue(app.navigationBars["New recurring expense"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Due every month on the"].exists)
        XCTAssertTrue(app.buttons["Remind me 7 days before"].exists)
        let paidFrom = app.buttons["Paid from"]
        XCTAssertTrue(paidFrom.exists, "Recurring shows Paid from in the same form")
        // Real accounts from the Accounts system, by name.
        paidFrom.tap()
        let picker = app.buttons.matching(NSPredicate(format: "label CONTAINS 'KES'"))
        XCTAssertTrue(picker.firstMatch.waitForExistence(timeout: 5), "account choices listed")
        snapshot("D2 paid from choices")
        picker.firstMatch.tap()
        XCTAssertTrue(paidFrom.waitForExistence(timeout: 5))
        XCTAssertNotEqual(paidFrom.value as? String, "None", "the chosen account is shown")
        snapshot("D new recurring expense fields")

        app.navigationBars["New recurring expense"].buttons["Recurring Expenses"].tap()
        XCTAssertTrue(app.navigationBars["Recurring Expenses"].waitForExistence(timeout: 5), "back to the list")
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        snapshot("E back on the list")

        app.buttons["One-off"].tap()
        XCTAssertTrue(app.navigationBars["Add expense"].waitForExistence(timeout: 5), "One-off form again")
        app.navigationBars["Add expense"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(expense.waitForExistence(timeout: 5), "back on Home")
    }
}
