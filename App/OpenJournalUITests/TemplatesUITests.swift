import XCTest

/// Templates with `-uitest-memory` and a fixed clock and language: Settings › Journal › Templates lists the
/// built-ins, "+" adds one that the user names, writes and makes the default; swipe deletes, "Restore built-in
/// templates" asks first, then brings the built-ins back. A new entry starts with the default template, and the editor's Template menu
/// changes it while the entry is blank only.
final class TemplatesUITests: XCTestCase {
    /// 21:00 on 18 December 2026 on this iPhone's clock: the journal day is Friday, 18 December 2026.
    private static var friday: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)) ?? Date()
    }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-now", String(Self.friday.timeIntervalSince1970),
            "-AppleLanguages", "(en)", "-AppleLocale", "en_GB",
        ]
        app.launch()
        return app
    }

    @MainActor
    private func openTemplates(_ app: XCUIApplication) {
        let more = app.buttons["moreButton"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        let settings = app.buttons["settingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        // The row is near the end of the list: scroll to it when it is not on screen.
        let row = app.buttons["templatesRow"]
        if !row.waitForExistence(timeout: 3) || !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.navigationBars["Templates"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testEditTemplateAndUseIt() {
        let app = launch()
        openTemplates(app)
        for name in ["Topics", "Topics + Highlight + Gratitude", "Morning pages"] {
            XCTAssertTrue(app.buttons[name].exists, name)
        }
        XCTAssertTrue(
            app.staticTexts["Templates stay on this iPhone, encrypted with your journal key. They do not sync."].exists)

        // "+": a new template, named and written by the user, made the default.
        app.buttons["addTemplateButton"].tap()
        let name = app.textFields["templateNameField"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        XCTAssertEqual(name.value as? String, "New template")
        name.tap()
        name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 12) + "Evening")
        let body = app.textViews["templateBodyEditor"]
        XCTAssertTrue(body.exists)
        body.tap()
        body.typeText("Wins")
        let toggle = app.switches["templateDefaultToggle"]
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.switches.firstMatch.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        app.navigationBars.buttons["Templates"].tap()
        XCTAssertTrue(app.navigationBars["Templates"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Evening"].waitForExistence(timeout: 5))

        // Swipe to delete; "Restore built-in templates" asks first, then brings it back, and the user's own template
        // stays.
        app.buttons["Morning pages"].swipeLeft()
        let delete = app.buttons["Delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        XCTAssertTrue(app.buttons["Morning pages"].waitForNonExistence(timeout: 5))
        app.buttons["restoreTemplatesButton"].tap()
        let restore = app.buttons["Restore"]
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Your changes to the built-in templates will be replaced."].exists)
        XCTAssertFalse(app.buttons["Morning pages"].exists)
        restore.tap()
        XCTAssertTrue(app.buttons["Morning pages"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Evening"].exists)

        // A new entry starts with the default template; the title stays the day's, and nothing is there to keep yet.
        app.navigationBars.buttons["Settings"].tap()
        app.buttons["settingsDoneButton"].tap()
        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 10))
        plus.tap()
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()
        let entry = app.textViews["entryBodyEditor"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        XCTAssertEqual(entry.value as? String, "Wins\n")
        XCTAssertEqual(app.textFields["entryTitleField"].value as? String, "Friday, 18 Dec 2026")
        XCTAssertFalse(app.buttons["doneButton"].isEnabled)

        // The Template menu, a small capsule above the text (not in the toolbar), changes the text while it is blank.
        let menu = app.buttons["editorTemplateButton"]
        XCTAssertTrue(menu.exists)
        XCTAssertLessThanOrEqual(menu.frame.maxY, entry.frame.minY)
        menu.tap()
        let gratitude = app.buttons["Topics + Highlight + Gratitude"]
        XCTAssertTrue(gratitude.waitForExistence(timeout: 5))
        gratitude.tap()
        XCTAssertEqual(entry.value as? String, "\n\nHighlight\n\n\nGrateful for\n\n")
        XCTAssertEqual(app.textFields["entryTitleField"].value as? String, "Friday, 18 Dec 2026")
        XCTAssertFalse(app.buttons["doneButton"].isEnabled)

        // Typed text: the menu goes, and Done saves the entry.
        entry.tap()
        entry.typeText("Thankful")
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["doneButton"].isEnabled)
        app.buttons["doneButton"].tap()
        XCTAssertTrue(plus.waitForExistence(timeout: 10))
        let card = app.buttons.matching(
            NSPredicate(format: "identifier == 'entryCard' AND label CONTAINS %@", "Thankful")
        ).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5))
    }
}
