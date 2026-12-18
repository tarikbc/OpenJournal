import XCTest

final class WriteEntryUITests: XCTestCase {
    @MainActor
    func testWriteEntryShowsInList() {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory"]
        app.launch()

        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.tap()

        // "+" opens Today's photos first; Skip writes without photos.
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        XCTAssertEqual(skip.label, "Skip")
        skip.tap()

        let titleField = app.textFields["entryTitleField"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 5))
        titleField.tap()
        titleField.typeText("Morning walk")

        let body = app.textViews["entryBodyEditor"]
        body.tap()
        body.typeText("Cold and bright.")

        app.buttons["doneButton"].tap()
        XCTAssertTrue(app.staticTexts["Morning walk"].waitForExistence(timeout: 10))
    }
}
