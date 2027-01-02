import XCTest

/// The app's name where it is always on show, and the credit to the app it is based on.
@MainActor
final class ShownNameUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch() -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-storageRoot", "shownName", "-resetStorage", "-seedLibrary", "3"]
        app.launch()
        XCTAssertTrue(app.buttons["notebook.Physics II 3"].waitForExistence(timeout: 30))
        return app
    }

    /// Settings' button is in the sidebar on an iPad.
    private func showSettingsButton(_ app: XCUIApplication) -> XCUIElement {
        let settings = app.buttons["Settings"].firstMatch
        if !settings.waitForExistence(timeout: 10) || !settings.isHittable { app.buttons["ToggleSidebar"].firstMatch.tap() }
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        return settings
    }

    func testTheSidebarIsTitledDivit() throws {
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .phone, "the sidebar is an iPad's")
        let app = launch()
        _ = showSettingsButton(app)
        XCTAssertTrue(app.staticTexts["Divit"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["OwlLuna"].exists)
    }

    func testAboutNamesDivitAndCreditsOwlLuna() throws {
        let app = launch()
        showSettingsButton(app).tap()
        XCTAssertTrue(app.element("settings.pencil.smoothness").waitForExistence(timeout: 10))
        let credit = app.element("settings.about.author")
        for _ in 0..<12 where !credit.exists || !credit.isHittable { app.scrollSettings() }
        XCTAssertTrue(credit.exists, "About is at the end of Settings")
        XCTAssertTrue(credit.label.hasPrefix("Based on OwlLuna by Owais Khan"), credit.label)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Divit' AND label CONTAINS 'Version'")).firstMatch.exists)
    }
}
