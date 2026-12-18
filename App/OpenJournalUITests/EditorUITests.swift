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
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("market")
        let result = app.buttons["Add Pinheiros market"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.tap()
        XCTAssertTrue(app.buttons["Remove place Pinheiros market"].waitForExistence(timeout: 5))

        // Saved: the entry opens with both.
        app.buttons["doneButton"].tap()
        let row = app.staticTexts["Cold and **bright**"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.buttons["Remove place Pinheiros market"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.textViews["entryBodyEditor"].value as? String, "Cold and **bright**")
    }
}
