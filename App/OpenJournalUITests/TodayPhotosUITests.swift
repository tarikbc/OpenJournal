import XCTest

/// Today's photos with the demo photos of `-uitest-memory`: Immich photos, a photo still on the iPhone, and places.
final class TodayPhotosUITests: XCTestCase {
    @MainActor
    func testAddPhotosAndPlaceToNewEntry() {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory"]
        app.launch()

        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.tap()

        // Immich's photos, then the iPhone photo once it is checked.
        let cells = app.buttons.matching(identifier: "todayCell")
        XCTAssertTrue(cells.element(boundBy: 0).waitForExistence(timeout: 10))
        let onIPhone = app.buttons.matching(
            NSPredicate(format: "identifier == 'todayCell' AND label CONTAINS 'still on this iPhone'")
        ).firstMatch
        XCTAssertTrue(onIPhone.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["From Immich · 7 photos, 1 video · 2 on iPhone"].exists)

        // Picked in this order: the iPhone photo, then the first Immich photo, then a place.
        onIPhone.tap()
        cells.element(boundBy: 0).tap()
        // The places are under the grid: scroll them out from under the Add button.
        app.swipeUp()
        let place = app.buttons["Add Pinheiros market"]
        XCTAssertTrue(place.waitForExistence(timeout: 10))
        place.tap()
        let finish = app.buttons["todayFinishButton"]
        XCTAssertEqual(finish.label, "Add 2 photos and 1 place")
        finish.tap()

        // The editor has them in the order picked, and Done saves them inside the entry.
        let tiles = app.descendants(matching: .any).matching(identifier: "editorMediaTile")
        XCTAssertTrue(tiles.element(boundBy: 0).waitForExistence(timeout: 10))
        XCTAssertEqual(tiles.count, 2)
        XCTAssertEqual(tiles.element(boundBy: 0).label, "Photo 1 of 2, still on this iPhone")
        XCTAssertEqual(tiles.element(boundBy: 1).label, "Photo 2 of 2")
        XCTAssertTrue(app.buttons["Remove place Pinheiros market"].exists)
        let titleField = app.textFields["entryTitleField"]
        titleField.tap()
        titleField.typeText("Market day")
        app.buttons["doneButton"].tap()

        // The card opens the reading view; Edit opens the editor with them.
        let row = app.staticTexts["Market day"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let edit = app.buttons["editEntryButton"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        edit.tap()
        XCTAssertTrue(tiles.element(boundBy: 0).waitForExistence(timeout: 10))
        XCTAssertEqual(tiles.count, 2)
        XCTAssertTrue(app.buttons["Remove place Pinheiros market"].exists)

        // From the editor: Today's photos opens on the entry's day and adds after the entry's photos.
        app.buttons["editorTodayPhotosButton"].tap()
        let more = app.buttons.matching(
            NSPredicate(format: "identifier == 'todayCell' AND label CONTAINS 'still on this iPhone'")
        ).element(boundBy: 1)
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        let add = app.buttons["todayFinishButton"]
        XCTAssertFalse(add.isEnabled)
        more.tap()
        XCTAssertEqual(add.label, "Add 1 photo")
        add.tap()
        XCTAssertTrue(tiles.element(boundBy: 2).waitForExistence(timeout: 10))
        XCTAssertEqual(tiles.count, 3)
        XCTAssertEqual(tiles.element(boundBy: 2).label, "Photo 3 of 3, still on this iPhone")
    }
}
