import XCTest

/// The editor with the demo data of `-uitest-memory`: a new entry's title is its day, Text style shows bold without
/// marks, and the Place sheet adds a place.
final class EditorUITests: XCTestCase {
    /// 21:00 on 18 December 2026 on this iPhone's clock: the journal day is Friday, 18 December 2026.
    private static var friday: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)) ?? Date()
    }

    @MainActor
    func testTextStyleAndPlace() {
        let app = XCUIApplication()
        // A fixed clock and British English, so the day and its title are known.
        app.launchArguments += [
            "-uitest-memory", "-uitest-now", String(Self.friday.timeIntervalSince1970),
            "-AppleLanguages", "(en)", "-AppleLocale", "en_GB",
        ]
        app.launch()

        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.tap()
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()

        // The new entry's title is its day. It opens ready to type in its text (the keyboard is up, so the note
        // "Encrypted on this iPhone" hides); Done is off until there is something to keep (the day's title alone is
        // not).
        let title = app.textFields["entryTitleField"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.value as? String, "Friday, 18 Dec 2026")
        XCTAssertTrue(app.keyboards.element.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Encrypted on this iPhone. Syncs when online."].exists)
        XCTAssertFalse(app.buttons["doneButton"].isEnabled)

        // Bold on the word at the cursor: bold in the text, with no Markdown marks. (The text starts with a bullet; the
        // text view's last newline is not text.)
        let body = app.textViews["entryBodyEditor"]
        body.tap()
        body.typeText("Cold and bright")
        app.buttons["editorTextStyleButton"].tap()
        let bold = app.buttons["Bold"]
        XCTAssertTrue(bold.waitForExistence(timeout: 5))
        bold.tap()
        XCTAssertEqual(body.value as? String, "Cold and bright\n")

        // A place from the search.
        app.buttons["editorPlaceButton"].tap()
        // The Place sheet's own field: the timeline's search field is still in the tree behind the sheets.
        let search = app.otherElements["placePicker"].searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("market")
        let result = app.buttons["Add Pinheiros market"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.tap()
        XCTAssertTrue(app.buttons["Remove place Pinheiros market"].waitForExistence(timeout: 5))

        // Saved: the card shows the day's title and the text styled, as a bullet; the entry opens in the reading view,
        // then in the editor with all three. The title says the date, so the card's footer has only the place and the
        // reading view's date line only the time.
        app.buttons["doneButton"].tap()
        let row = app.staticTexts["• Cold and bright"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Friday, 18 Dec 2026"].exists)
        let card = app.buttons.matching(identifier: "entryCard").firstMatch
        XCTAssertTrue(card.label.contains("Pinheiros market"), card.label)
        XCTAssertFalse(card.label.contains("Today"), card.label)
        row.tap()
        let edit = app.buttons["editEntryButton"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["entryPlaceCard"].exists)
        XCTAssertEqual(app.staticTexts["entryTitle"].label, "Friday, 18 Dec 2026")
        let dateLine = app.staticTexts["entryDateLine"]
        XCTAssertTrue(dateLine.exists)
        XCTAssertFalse(dateLine.label.localizedCaseInsensitiveContains("December"), dateLine.label)
        edit.tap()
        XCTAssertTrue(app.buttons["Remove place Pinheiros market"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.textViews["entryBodyEditor"].value as? String, "Cold and bright\n")
        XCTAssertEqual(title.value as? String, "Friday, 18 Dec 2026")
    }

    /// The media viewer over the editor does not close the editor for the app: when the journal locks from the
    /// background, the open editor's draft is saved, and the editor opens again after the unlock.
    @MainActor
    func testEditorStaysOpenUnderTheViewerThroughALock() {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory", "-uitest-lock-after", "1"]
        app.launch()

        app.buttons["newEntryButton"].tap()
        let cells = app.buttons.matching(identifier: "todayCell")
        XCTAssertTrue(cells.element(boundBy: 0).waitForExistence(timeout: 10))
        cells.element(boundBy: 0).tap()
        app.buttons["todayFinishButton"].tap()
        let title = app.textFields["entryTitleField"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.replaceText(with: "Under the viewer")

        // The viewer opens over the editor; the app goes to the background long enough to lock.
        let tile = app.descendants(matching: .any).matching(identifier: "editorMediaTile").element(boundBy: 0)
        tile.tap()
        XCTAssertTrue(app.buttons["mediaViewerClose"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        sleep(3)
        app.activate()

        // After the unlock the editor is back with the saved title; nothing is left to save.
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        XCTAssertEqual(title.value as? String, "Under the viewer")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "editorMediaTile").count, 1)
        app.buttons["cancelButton"].tap()
        XCTAssertTrue(app.staticTexts["Under the viewer"].waitForExistence(timeout: 10))
    }
}

extension XCUIElement {
    /// Puts `text` in place of the field's text: a new entry's title starts with its day ("Friday, 18 Dec 2026").
    @MainActor
    func replaceText(with text: String) {
        // A tap at the right end puts the cursor after the text.
        coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        let current = value as? String ?? ""
        typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + text)
    }
}
