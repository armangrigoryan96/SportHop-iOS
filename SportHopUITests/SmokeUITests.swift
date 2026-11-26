import XCTest

/// End-to-end smoke checks for SC-01 acceptance criterion 4: all tabs work on a
/// small phone with the largest accessibility text size, in English and Russian.
/// Run on "iPhone SE (3rd generation)" (CI does). Screenshots are attached to the test report.
final class SmokeUITests: XCTestCase {
    private struct Strings {
        let tabs: [String]
        let createEvent: String
        let continueAsTestUser: String
        let newEvent: String
    }

    private let english = Strings(
        tabs: ["Discover", "My events", "Chat"],
        createEvent: "Create event",
        continueAsTestUser: "Continue as test user",
        newEvent: "New event"
    )
    private let russian = Strings(
        tabs: ["Обзор", "Мои события", "Чат"],
        createEvent: "Создать событие",
        continueAsTestUser: "Продолжить как тестовый пользователь",
        newEvent: "Новое событие"
    )

    private let pendingActionKey = "pendingProtectedAction"

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(language: String, largestText: Bool, mockBackend: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-appLanguage", language]
        // Test-user and email-code sign-in only exist with the built-in mock auth.
        if mockBackend {
            app.launchArguments += ["-mockBackend", "YES"]
        }
        // Don't reopen a sign-in left pending by a previous test run.
        app.launchArguments += ["-\(pendingActionKey)", ""]
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        return app
    }

    private func visitAllTabs(_ app: XCUIApplication, strings: Strings, name: String) {
        for tab in strings.tabs {
            let button = app.tabBars.buttons[tab]
            XCTAssertTrue(button.waitForExistence(timeout: 5), "Tab \(tab) missing")
            button.tap()
            // A tap during the previous tab's transition is sometimes dropped at XXXL text; retry once.
            if !app.navigationBars[tab].waitForExistence(timeout: 3) { button.tap() }
            XCTAssertTrue(app.navigationBars[tab].waitForExistence(timeout: 5), "Screen \(tab) didn't open")
            attachScreenshot(app, name: "\(name) – \(tab)")
        }
    }

    func testAllTabsEnglishLargestText() {
        visitAllTabs(launch(language: "en", largestText: true), strings: english, name: "EN XXXL")
    }

    func testAllTabsRussianLargestText() {
        visitAllTabs(launch(language: "ru", largestText: true), strings: russian, name: "RU XXXL")
    }

    func testGuestCreateEventAsksToSignInThenContinues() {
        let app = launch(language: "en", largestText: false, mockBackend: true)

        app.buttons[english.createEvent].firstMatch.tap()
        let continueButton = app.buttons[english.continueAsTestUser]
        XCTAssertTrue(continueButton.waitForExistence(timeout: 5), "Sign-in sheet didn't appear for guest")
        attachScreenshot(app, name: "Sign-in sheet")

        continueButton.tap()
        XCTAssertTrue(app.navigationBars[english.newEvent].waitForExistence(timeout: 5),
                      "Create event didn't resume after sign-in")
    }

    func testGuestPeopleAsksToSignIn() {
        let app = launch(language: "en", largestText: false)
        let people = app.buttons["Who's in town"]
        XCTAssertTrue(people.waitForExistence(timeout: 5))
        people.tap()
        XCTAssertTrue(app.staticTexts["Meet people in this city"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Sign in"].exists)
        attachScreenshot(app, name: "EN – People (guest)")
    }

    func testEmailCodeSignInLeadsToAgeGate() {
        let app = launch(language: "en", largestText: false, mockBackend: true)

        // Profile opens from the photo in the Discover header.
        app.navigationBars.buttons["Profile"].tap()
        app.buttons["Sign in"].firstMatch.tap()
        let email = app.buttons["Continue with email"]
        XCTAssertTrue(email.waitForExistence(timeout: 5))
        attachScreenshot(app, name: "Sign-in choices")
        email.tap()

        let emailField = app.textFields["Email"]
        XCTAssertTrue(emailField.waitForExistence(timeout: 5))
        emailField.tap()
        emailField.typeText("ana@example.com")
        app.buttons["Send code"].tap()

        let codeField = app.textFields["Code"]
        XCTAssertTrue(codeField.waitForExistence(timeout: 5), "Code step didn't appear")
        codeField.tap()
        codeField.typeText("123456")
        app.buttons["verifyEmailCode"].tap()

        XCTAssertTrue(app.staticTexts["Before you start"].waitForExistence(timeout: 5),
                      "New account didn't start at the age gate")
        XCTAssertTrue(app.switches["I confirm I am 18 or older"].exists)
        attachScreenshot(app, name: "Age gate")
    }

    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
