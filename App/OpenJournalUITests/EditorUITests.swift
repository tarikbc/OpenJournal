import XCTest

/// The editor with the demo data of `-uitest-memory`: Text style writes Markdown, and the Place sheet adds a place.
final class EditorUITests: XCTestCase {
    @MainActor
    func testTextStyleAndPlace() {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory"]
        app.launch()

        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.tap()
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()

        // The note and the toolbar show; Done is off until there is something to keep.
        XCTAssertTrue(app.staticTexts["Encrypted on this iPhone. Syncs when online."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["doneButton"].isEnabled)

        // Bold on the word at the cursor: plain Markdown in the text.
        let body = app.textViews["entryBodyEditor"]
        body.tap()
        body.typeText("Cold and bright")
        app.buttons["editorTextStyleButton"].tap()
        let bold = app.buttons["Bold"]
        XCTAssertTrue(bold.waitForExistence(timeout: 5))
        bold.tap()
        XCTAssertEqual(body.value as? String, "Cold and **bright**")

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

        // Saved: the card shows the text styled; the entry opens in the reading view, then in the editor with both.
        app.buttons["doneButton"].tap()
        let row = app.staticTexts["Cold and bright"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let edit = app.buttons["editEntryButton"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["entryPlaceCard"].exists)
        edit.tap()
        XCTAssertTrue(app.buttons["Remove place Pinheiros market"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.textViews["entryBodyEditor"].value as? String, "Cold and **bright**")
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
        title.tap()
        title.typeText("Under the viewer")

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
