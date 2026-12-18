import XCTest

/// The rich text editor with the demo data of `-uitest-memory` and a fixed clock and language: a new entry starts with a
/// bullet, Return adds the next one and ends the list on an empty one, Bold shows without marks, and the bullets are
/// saved, opened again and shown in the reading view. (The text view's value has no bullet characters: TextKit draws
/// them. A saved bullet shows as "•" on the card and in the reading view.)
final class RichEditorUITests: XCTestCase {
    /// 21:00 on 18 December 2026 on this iPhone's clock: the journal day is Friday, 18 December 2026.
    private static var friday: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)) ?? Date()
    }

    @MainActor
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-now", String(Self.friday.timeIntervalSince1970),
            "-AppleLanguages", "(en)", "-AppleLocale", "en_GB",
        ] + arguments
        app.launch()
        return app
    }

    @MainActor
    private func card(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == 'entryCard' AND label CONTAINS %@", text)).firstMatch
    }

    @MainActor
    func testTopicsAsBullets() {
        let app = launch()
        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.tap()
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()

        // A new entry: its day as the title and one empty bullet (so no "Start writing…"); nothing to keep yet.
        let body = app.textViews["entryBodyEditor"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["entryTitleField"].value as? String, "Friday, 18 Dec 2026")
        XCTAssertEqual(body.value as? String, "\n")
        XCTAssertFalse(app.staticTexts["Start writing…"].exists)
        XCTAssertFalse(app.buttons["doneButton"].isEnabled)

        // Topics: Return adds the next bullet; Return on the empty bullet ends the list.
        body.tap()
        body.typeText("Gym at 7\nLunch with Ana\n\nA slow day")
        XCTAssertEqual(body.value as? String, "Gym at 7\nLunch with Ana\nA slow day\n")
        XCTAssertTrue(app.buttons["doneButton"].isEnabled)

        // Bold on the word at the cursor: bold in the text view, with no marks.
        app.buttons["editorTextStyleButton"].tap()
        let bold = app.buttons["Bold"]
        XCTAssertTrue(bold.waitForExistence(timeout: 5))
        bold.tap()
        XCTAssertEqual(body.value as? String, "Gym at 7\nLunch with Ana\nA slow day\n")

        // Saved: the card and the reading view show the two topics as bullets, then the normal line.
        app.buttons["doneButton"].tap()
        let card = card(app, containing: "Gym at 7")
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["• Gym at 7\n• Lunch with Ana\nA slow day"].exists)
        card.tap()
        let reading = app.staticTexts.matching(identifier: "entryBody").firstMatch
        XCTAssertTrue(reading.waitForExistence(timeout: 10))
        XCTAssertEqual(reading.label, "• Gym at 7\n• Lunch with Ana\nA slow day")

        // Opened again: the same text, and an edit keeps the bullets.
        app.buttons["editEntryButton"].tap()
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertEqual(body.value as? String, "Gym at 7\nLunch with Ana\nA slow day\n")
        // A tap below the text puts the cursor at its end. (A plain tap() on a text view taps its first character.)
        body.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap()
        body.typeText(" again")
        app.buttons["doneButton"].tap()
        XCTAssertTrue(reading.waitForExistence(timeout: 10))
        XCTAssertEqual(reading.label, "• Gym at 7\n• Lunch with Ana\nA slow day again")
    }

    /// A new entry opens ready for the first topic: the cursor after the empty bullet and the keyboard up, with no tap.
    /// From "+" with Skip, and from Today's photos with a photo.
    @MainActor
    func testNewEntryOpensReadyToType() {
        let app = launch()
        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.tap()
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()
        let body = app.textViews["entryBodyEditor"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.element.waitForExistence(timeout: 5))
        app.typeText("Gym")
        XCTAssertEqual(body.value as? String, "Gym\n")
        XCTAssertTrue(app.buttons["doneButton"].isEnabled)
        app.buttons["doneButton"].tap()
        XCTAssertTrue(app.staticTexts["• Gym"].waitForExistence(timeout: 10))

        // Today's photos with a photo, then the editor.
        plus.tap()
        let cell = app.buttons.matching(identifier: "todayCell").element(boundBy: 0)
        XCTAssertTrue(cell.waitForExistence(timeout: 10))
        cell.tap()
        app.buttons["todayFinishButton"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["editorMediaTile"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.keyboards.element.waitForExistence(timeout: 5))
        app.typeText("Run")
        XCTAssertEqual(body.value as? String, "Run\n")
        XCTAssertTrue(app.buttons["doneButton"].isEnabled)
    }

    /// An entry with bullets and bold that is opened and closed without an edit is not changed: Cancel closes at once.
    @MainActor
    func testOpeningAnEntryWithoutAnEditChangesNothing() {
        let app = launch(["-uitest-demo-journal"])
        let market = card(app, containing: "Market day")
        XCTAssertTrue(market.waitForExistence(timeout: 15))
        market.tap()
        let reading = app.staticTexts.matching(identifier: "entryBody").firstMatch
        XCTAssertTrue(reading.waitForExistence(timeout: 10))
        let before = reading.label
        XCTAssertTrue(before.contains("• Ana laughing at the pastel line"), before)

        app.buttons["editEntryButton"].tap()
        let body = app.textViews["entryBodyEditor"]
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertTrue((body.value as? String ?? "").contains("Grateful for:\na morning with no plans\n"))
        // An opened entry does not take the focus: no keyboard, and the note shows.
        XCTAssertTrue(app.staticTexts["Encrypted on this iPhone. Syncs when online."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.keyboards.element.exists)
        body.tap()
        app.buttons["cancelButton"].tap()
        XCTAssertFalse(app.staticTexts["Discard changes?"].waitForExistence(timeout: 2))
        XCTAssertTrue(reading.waitForExistence(timeout: 10))
        XCTAssertEqual(reading.label, before)
    }
}
