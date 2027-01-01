import XCTest

/// Real taps through the main navigation, the Home header actions and Profile.
final class NavigationUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
    }

    private func snapshot(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    func testFourTabsAndHeaderActions() {
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15))
        XCTAssertEqual(tabs.buttons.count, 4, "exactly four main destinations")
        XCTAssertEqual(tabs.buttons.allElementsBoundByIndex.map(\.label), ["Home", "Cashflow", "Activity", "Wealth"])
        XCTAssertFalse(tabs.buttons["Accounts"].exists, "Accounts lives inside Home")
        XCTAssertFalse(tabs.buttons["Profile"].exists)
        XCTAssertFalse(app.buttons["Add transaction"].exists, "the top-right + is gone from Home")

        let bell = app.buttons["Notifications"]
        let profile = app.buttons["Profile"]
        XCTAssertTrue(bell.waitForExistence(timeout: 5))
        XCTAssertTrue(profile.exists)
        XCTAssertLessThan(bell.frame.maxX, profile.frame.minX, "notifications, then profile")
        XCTAssertEqual(bell.frame.midY, profile.frame.midY, accuracy: 2, "horizontally aligned")
        XCTAssertGreaterThan(bell.frame.minX, app.frame.width / 2, "top-right")
        // The avatar shows the signed-in user's first initial (the greeting is "Hi, <first name>").
        let greeting = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Hi, '")).firstMatch
        if greeting.exists {
            let first = greeting.label.dropFirst(4).first.map { String($0).uppercased() } ?? ""
            XCTAssertEqual(profile.value as? String, first, "avatar initial matches the user's name")
        }
        XCTAssertEqual((profile.value as? String)?.count, 1)
        snapshot("1 home header")

        // Home actions: Income | Expense on one line, equal width and height;
        // Transfer below, spanning the row's full width (same left/right edges).
        let income = app.buttons["Add income"], expense = app.buttons["Add expense"], transfer = app.buttons["Add transfer"]
        XCTAssertTrue(income.waitForExistence(timeout: 10) && expense.exists && transfer.exists)
        XCTAssertEqual(income.frame.midY, expense.frame.midY, accuracy: 1, "same line")
        XCTAssertLessThan(income.frame.maxX, expense.frame.minX, "Income left, Expense right")
        XCTAssertEqual(income.frame.width, expense.frame.width, accuracy: 1, "equal width")
        XCTAssertEqual(income.frame.height, expense.frame.height, accuracy: 1, "equal height")
        XCTAssertGreaterThan(transfer.frame.minY, income.frame.maxY, "Transfer below")
        XCTAssertEqual(transfer.frame.minX, income.frame.minX, accuracy: 1, "left edges aligned")
        XCTAssertEqual(transfer.frame.maxX, expense.frame.maxX, accuracy: 1, "right edges aligned")
        XCTAssertEqual(transfer.frame.height, income.frame.height, accuracy: 1)

        // Expense form: Paid from is shown; with several accounts none is preselected.
        expense.tap()
        XCTAssertTrue(app.navigationBars["Add expense"].waitForExistence(timeout: 5))
        let paidFrom = app.buttons["Paid from"]
        XCTAssertTrue(paidFrom.waitForExistence(timeout: 5), "Paid from field")
        snapshot("1b add expense paid from")
        app.navigationBars["Add expense"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(bell.waitForExistence(timeout: 5))

        // Notifications panel opens and closes.
        bell.tap()
        XCTAssertTrue(app.navigationBars["Notifications"].waitForExistence(timeout: 5))
        snapshot("2 notifications panel")
        app.buttons["Close"].tap()
        XCTAssertTrue(bell.waitForExistence(timeout: 5))

        // Profile shows the signed-in user.
        profile.tap()
        XCTAssertTrue(app.navigationBars["Profile"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '@'")).firstMatch.waitForExistence(timeout: 5),
                      "email shown")
        XCTAssertTrue(app.buttons["Edit Profile"].exists)
        XCTAssertTrue(app.buttons["Change Password"].exists)
        snapshot("3 profile")

        // Edit Profile: prepopulated; nothing to save until something changes.
        app.buttons["Edit Profile"].tap()
        XCTAssertTrue(app.navigationBars["Edit Profile"].waitForExistence(timeout: 5))
        let nameField = app.textFields["Your name"]
        XCTAssertTrue(nameField.exists)
        XCTAssertFalse((nameField.value as? String ?? "").isEmpty, "name prepopulated")
        XCTAssertFalse(app.buttons["Save changes"].isEnabled)
        snapshot("4 edit profile")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Change Password: masked fields, validation, availability notice.
        app.buttons["Change Password"].tap()
        XCTAssertTrue(app.navigationBars["Change Password"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH 'Password changes aren'")).firstMatch.exists)
        let secure = app.secureTextFields
        XCTAssertEqual(secure.count, 3, "three masked fields")
        secure.element(boundBy: 0).tap(); secure.element(boundBy: 0).typeText("current pass 1")
        secure.element(boundBy: 1).tap(); secure.element(boundBy: 1).typeText("new password 1")
        secure.element(boundBy: 2).tap(); secure.element(boundBy: 2).typeText("new password 2")
        XCTAssertTrue(app.staticTexts["The passwords don't match."].waitForExistence(timeout: 3))
        app.buttons["Show new password"].tap()
        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "value == 'new password 1'")).firstMatch.exists,
                      "visibility toggle reveals the new password")
        snapshot("5 change password")
        XCTAssertFalse(app.buttons["Change password"].isEnabled)
    }

    /// Each tab opens its own screen, scrolls, and has the header actions.
    func testEachPrimaryScreen() {
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15))

        // Home: overview sections, scrolls to the end.
        XCTAssertTrue(app.staticTexts["Available to spend"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Notifications"].exists && app.buttons["Profile"].exists)
        snapshot("home top")
        let recent = app.staticTexts["Recent"]
        for _ in 0..<6 where !(recent.exists && recent.isHittable) { app.swipeUp() }
        XCTAssertTrue(recent.isHittable, "Home scrolls to Recent")
        snapshot("home scrolled")
        app.swipeDown(); app.swipeDown()

        // Cashflow: + Income / + Expense open the existing forms; summaries;
        // recurring management; no header actions.
        tabs.buttons["Cashflow"].tap()
        XCTAssertTrue(app.staticTexts["Cashflow"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Notifications"].exists || app.buttons["Profile"].exists, "Home only")
        let cfIncome = app.buttons["Add income"], cfExpense = app.buttons["Add expense"]
        XCTAssertTrue(cfIncome.waitForExistence(timeout: 5) && cfExpense.exists)
        XCTAssertEqual(cfIncome.frame.midY, cfExpense.frame.midY, accuracy: 1)
        XCTAssertTrue(app.staticTexts["Spending by category"].waitForExistence(timeout: 10))
        snapshot("cashflow top")
        cfIncome.tap()
        XCTAssertTrue(app.navigationBars["Add income"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Received in"].exists)
        app.navigationBars["Add income"].buttons.element(boundBy: 0).tap()
        cfExpense.tap()
        XCTAssertTrue(app.navigationBars["Add expense"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["One-off"].exists && app.buttons["Recurring"].exists, "same form, same selector")
        XCTAssertTrue(app.buttons["Paid from"].exists)
        app.navigationBars["Add expense"].buttons.element(boundBy: 0).tap()
        let manage = app.buttons["Recurring expenses"]
        for _ in 0..<6 where !(manage.exists && manage.isHittable) { app.swipeUp() }
        XCTAssertTrue(manage.isHittable)
        snapshot("cashflow scrolled")
        manage.tap()
        XCTAssertTrue(app.navigationBars["Recurring Expenses"].waitForExistence(timeout: 5), "recurring management")
        XCTAssertTrue(app.buttons["Add recurring expense"].waitForExistence(timeout: 5))
        app.navigationBars["Recurring Expenses"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(manage.waitForExistence(timeout: 5))

        // Activity: history with kind selector and search; no recurring entry point.
        tabs.buttons["Activity"].tap()
        XCTAssertTrue(app.staticTexts["Activity"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["Search transactions"].exists)
        for kind in ["All", "Income", "Expenses", "Transfers"] { XCTAssertTrue(app.buttons[kind].exists, kind) }
        XCTAssertFalse(app.buttons["Recurring"].exists, "no Recurring section in Activity")
        XCTAssertFalse(app.buttons["Add recurring expense"].exists, "no recurring creation in Activity")
        XCTAssertFalse(app.buttons["Add transaction"].exists, "no + menu")
        XCTAssertFalse(app.buttons["Notifications"].exists || app.buttons["Profile"].exists, "Home only")
        app.buttons["Expenses"].tap()
        snapshot("activity expenses")
        app.buttons["All"].tap()
        app.buttons["Filters"].tap()
        XCTAssertTrue(app.navigationBars["Filters"].waitForExistence(timeout: 5), "date/account/category filters")
        app.buttons["Cancel"].tap()

        // Accounts is no longer a tab (see AccountsNavigationUITests for Home → See all).
        XCTAssertFalse(tabs.buttons["Accounts"].exists)

        // Wealth: net worth breakdown and investments, scrolls to the end.
        tabs.buttons["Wealth"].tap()
        XCTAssertTrue(app.staticTexts["Net worth"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Investments"].exists)
        XCTAssertFalse(app.buttons["Notifications"].exists || app.buttons["Profile"].exists, "Home only")
        snapshot("wealth top")
        for section in ["Savings", "Debts and receivables"] {
            let header = app.staticTexts[section].firstMatch
            for _ in 0..<6 where !(header.exists && header.isHittable) { app.swipeUp() }
            XCTAssertTrue(header.exists, section)
        }
        XCTAssertTrue(app.staticTexts["Not tracked yet"].firstMatch.exists, "no invented figures")
        snapshot("wealth middle")
        let assets = app.staticTexts["Total assets"]
        for _ in 0..<6 where !(assets.exists && assets.isHittable) { app.swipeUp() }
        XCTAssertTrue(app.staticTexts["Assets and liabilities"].exists)
        XCTAssertTrue(assets.isHittable, "Wealth scrolls to the end")
        snapshot("wealth scrolled")

        // Tab state is kept: back to Home still shows Home.
        tabs.buttons["Home"].tap()
        XCTAssertTrue(app.staticTexts["Available to spend"].waitForExistence(timeout: 5))
    }
}
