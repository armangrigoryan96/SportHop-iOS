import XCTest

/// End-to-end smoke checks for SC-01 acceptance criterion 4: all four tabs work on a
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
        tabs: ["Discover", "My events", "Chat", "Profile"],
        createEvent: "Create event",
        continueAsTestUser: "Continue as test user",
        newEvent: "New event"
    )
    private let russian = Strings(
        tabs: ["Обзор", "Мои события", "Чат", "Профиль"],
        createEvent: "Создать событие",
        continueAsTestUser: "Продолжить как тестовый пользователь",
        newEvent: "Новое событие"
    )

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(language: String, largestText: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-appLanguage", language]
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
        let app = launch(language: "en", largestText: false)

        app.buttons[english.createEvent].firstMatch.tap()
        let continueButton = app.buttons[english.continueAsTestUser]
        XCTAssertTrue(continueButton.waitForExistence(timeout: 5), "Sign-in sheet didn't appear for guest")
        attachScreenshot(app, name: "Sign-in sheet")

        continueButton.tap()
        XCTAssertTrue(app.navigationBars[english.newEvent].waitForExistence(timeout: 5),
                      "Create event didn't resume after sign-in")
    }

    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
