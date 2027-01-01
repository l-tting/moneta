import XCTest

/// Login and Register with real taps, in an isolated session
/// (`-MonetaIsolatedSession`: in-memory tokens, no notifications), so the
/// simulator's signed-in user is never signed out or changed. Registers
/// throwaway users against the API the app is configured for.
final class AuthUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-MonetaIsolatedSession"]
        app.launch()
    }

    private func snapshot(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    private var title: XCUIElement { app.staticTexts["auth.title"] }
    private var submit: XCUIElement { app.buttons["auth.submit"] }
    private var email: XCUIElement { app.textFields["Email"] }
    private var securePassword: XCUIElement { app.secureTextFields["Password"] }

    private func type(_ text: String, into field: XCUIElement) {
        field.tap()
        field.typeText(text)
    }

    func testLoginScreenForgotPasswordAndSwitching() {
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        XCTAssertEqual(title.label, "Welcome back")
        XCTAssertTrue(email.exists && securePassword.exists)
        XCTAssertFalse(submit.isEnabled, "nothing to submit yet")
        XCTAssertTrue(app.buttons["Server settings"].exists, "server settings kept on Login")
        XCTAssertFalse(app.tabBars.firstMatch.exists, "isolated: starts signed out")
        snapshot("1 login")

        // Forgot password: information only; the sheet adds no inputs.
        let inputsBefore = app.textFields.count + app.secureTextFields.count
        app.buttons["Forgot password?"].tap()
        XCTAssertTrue(app.staticTexts["Password reset isn't available yet"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields.count + app.secureTextFields.count, inputsBefore, "collects nothing")
        snapshot("2 forgot password")
        app.buttons["Got it"].tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))

        // Register mode: same components, name field and live requirement.
        app.buttons["Create an account"].tap()
        XCTAssertTrue(app.staticTexts["Create your account"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["Name (optional)"].exists)
        XCTAssertFalse(app.buttons["Forgot password?"].exists)
        let rule = app.descendants(matching: .any)["auth.requirement"]
        XCTAssertTrue(rule.exists, "password requirement shown")
        XCTAssertEqual(rule.value as? String, "Not met")
        type("short", into: securePassword)
        snapshot("3 register requirement not met")
        securePassword.typeText("123")
        XCTAssertEqual(rule.value as? String, "Met", "live feedback at 8 characters")
        snapshot("4 register requirement met")
        app.buttons["Sign in"].tap()
        XCTAssertTrue(app.staticTexts["Welcome back"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.textFields["Name (optional)"].exists)
    }

    func testPasswordVisibilityAndKeyboard() {
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        type("secret pass", into: securePassword)
        app.buttons["Show password"].tap()
        let visible = app.textFields["Password"]
        XCTAssertTrue(visible.waitForExistence(timeout: 3))
        XCTAssertEqual(visible.value as? String, "secret pass", "revealed")
        snapshot("5 password visible")
        app.buttons["Hide password"].tap()
        XCTAssertTrue(securePassword.waitForExistence(timeout: 3), "hidden again")
        XCTAssertNotEqual(securePassword.value as? String, "secret pass")

        // With the keyboard up (software keyboard), the button stays reachable.
        securePassword.tap()
        let keyboard = app.keyboards.firstMatch
        // Wait until the keyboard has slid fully on screen (none when a
        // hardware keyboard is connected).
        var onScreen = false
        for _ in 0..<30 {
            if keyboard.exists, keyboard.frame.maxY <= app.frame.maxY + 1, keyboard.frame.height > 100 { onScreen = true; break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        if onScreen {
            XCTContext.runActivity(named: "keyboard frame \(keyboard.frame), submit \(submit.frame)") { _ in }
            XCTAssertTrue(submit.isHittable, "submit button above the keyboard")
            XCTAssertLessThan(submit.frame.maxY, app.keyboards.firstMatch.frame.minY + 1)
            snapshot("6 keyboard")
        } else {
            XCTContext.runActivity(named: "keyboard check skipped: no on-screen keyboard (hardware keyboard connected?)") { _ in }
        }
    }

    func testInvalidLoginAndInvalidRegistration() {
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        type("nobody-\(UUID().uuidString.prefix(6))@example.com", into: email)
        type("wrong password", into: securePassword)
        submit.tap()
        let bad = app.staticTexts["Incorrect email or password."]
        XCTAssertTrue(bad.waitForExistence(timeout: 10), "clear inline error")
        XCTAssertEqual(title.label, "Welcome back", "still on Login")
        XCTAssertFalse(app.buttons["Signed in"].exists, "never a success state")
        XCTAssertTrue(submit.isEnabled, "can try again")
        snapshot("7 invalid login")
        // Editing clears the message.
        securePassword.tap(); securePassword.typeText("x")
        XCTAssertTrue(bad.waitForNonExistence(timeout: 3))

        app.buttons["Create an account"].tap()
        XCTAssertTrue(app.staticTexts["Create your account"].waitForExistence(timeout: 5))
        email.tap()
        email.press(forDuration: 1.0)
        if app.menuItems["Select All"].waitForExistence(timeout: 2) { app.menuItems["Select All"].tap() }
        email.typeText(XCUIKeyboardKey.delete.rawValue)
        email.typeText("amina")
        securePassword.tap()
        securePassword.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20) + "short")
        submit.tap()
        XCTAssertTrue(app.staticTexts["Enter a valid email address, like name@example.com."].waitForExistence(timeout: 5))
        XCTAssertEqual(app.descendants(matching: .any)["auth.requirement"].value as? String, "Not met, required",
                       "the length rule is flagged (one message, not two)")
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        snapshot("8 invalid registration")
    }

    /// Register a new user (success → Home), relaunch signed out, then log
    /// in with the same credentials (success → Home).
    func testRegisterThenLogin() {
        let address = "ui-auth-\(UUID().uuidString.prefix(8).lowercased())@example.com"
        let password = "correct horse battery"
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        app.buttons["Create an account"].tap()
        XCTAssertTrue(app.staticTexts["Create your account"].waitForExistence(timeout: 5))
        type("UI Test", into: app.textFields["Name (optional)"])
        type(address, into: email)
        type(password, into: securePassword)
        snapshot("9 register filled")
        submit.tap()
        // The success state is brief (~0.4 s); record whether it was seen.
        let created = app.buttons["Account created"].waitForExistence(timeout: 5)
        XCTContext.runActivity(named: "success state seen: \(created)") { _ in }
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 10), "into the app after registering")
        XCTAssertTrue(app.staticTexts["Available to spend"].waitForExistence(timeout: 10), "Home")
        snapshot("10 home after register")

        app.terminate()
        app.launch()
        XCTAssertTrue(title.waitForExistence(timeout: 15), "isolated relaunch is signed out")
        type(address, into: email)
        type(password, into: securePassword)
        submit.tap()
        XCTAssertTrue(tabs.waitForExistence(timeout: 10), "into the app after logging in")
        XCTAssertTrue(app.staticTexts["Available to spend"].waitForExistence(timeout: 10))
        snapshot("11 home after login")
    }
}
