import XCTest

/// The timeline's collage cards and the reading view, with the demo data of `-uitest-memory`.
final class TimelineUITests: XCTestCase {
    /// A photo from the (fake) photo library that Immich does not have yet: it shows on the card with
    /// "1 photo still on iPhone", in the reading view, and full screen. Then the entry is deleted from the reading view.
    @MainActor
    func testPhotoFromTheLibraryShowsOnTheCardAndInTheReadingView() {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory"]
        app.launch()

        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["No entries yet"].exists)
        plus.tap()
        let onIPhone = app.buttons.matching(
            NSPredicate(format: "identifier == 'todayCell' AND label CONTAINS 'still on this iPhone'")
        ).firstMatch
        XCTAssertTrue(onIPhone.waitForExistence(timeout: 10))
        onIPhone.tap()
        let finish = app.buttons["todayFinishButton"]
        XCTAssertEqual(finish.label, "Add 1 photo")
        finish.tap()
        let title = app.textFields["entryTitleField"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        title.typeText("Photo day")
        app.buttons["doneButton"].tap()

        // The card: the photo in the collage, the badge, the title and the journal day.
        let card = app.buttons.matching(identifier: "entryCard").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertTrue(card.label.contains("1 photo still on iPhone"), card.label)
        XCTAssertTrue(card.label.contains("Photo day"), card.label)
        XCTAssertTrue(card.label.contains("Today"), card.label)
        XCTAssertFalse(app.staticTexts["No entries yet"].exists)

        // The card's actions: Edit opens the editor on the entry.
        app.buttons["entryActionsButton"].tap()
        let editAction = app.buttons["Edit"]
        XCTAssertTrue(editAction.waitForExistence(timeout: 5))
        editAction.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.value as? String, "Photo day")
        app.buttons["cancelButton"].tap()
        XCTAssertTrue(card.waitForExistence(timeout: 10))

        // The reading view: the photo at the top, the title; a tap shows it full screen.
        card.tap()
        let cell = app.buttons["entryMediaCell"]
        XCTAssertTrue(cell.waitForExistence(timeout: 10))
        XCTAssertEqual(cell.label, "Open photo 1 of 1, still on this iPhone")
        XCTAssertEqual(app.staticTexts["entryTitle"].label, "Photo day")
        XCTAssertTrue(app.staticTexts["1 photo still on iPhone"].exists)
        cell.tap()
        let close = app.buttons["mediaViewerClose"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()

        // Delete from More: back on an empty journal.
        let more = app.buttons["entryMoreButton"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        more.tap()
        let delete = app.buttons["deleteEntryButton"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        let confirm = app.buttons["Delete Entry"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["No entries yet"].waitForExistence(timeout: 10))
        XCTAssertFalse(card.exists)
    }

    /// Imported entries show "Imported" and the mood on the card, and their extras in the reading view.
    @MainActor
    func testImportedEntryShowsItsExtras() {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory", "-uitest-demo-journal"]
        app.launch()

        let card = app.buttons.matching(
            NSPredicate(format: "identifier == 'entryCard' AND label CONTAINS 'Rainy Thursday'")
        ).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        XCTAssertTrue(card.label.contains("Imported"), card.label)
        XCTAssertTrue(card.label.contains("Mood: Calm"), card.label)
        // The third card starts under the bottom bar (search field and "+"): scroll it up first.
        app.swipeUp()
        card.tap()

        let extra = app.descendants(matching: .any).matching(identifier: "entryExtra").firstMatch
        XCTAssertTrue(extra.waitForExistence(timeout: 10))
        XCTAssertEqual(extra.label, "Music: Clair de Lune · Debussy")
        XCTAssertTrue(app.staticTexts["Imported"].exists)
        XCTAssertFalse(app.buttons["entryMediaCell"].exists)

        // Back on the timeline, Delete from the first card's actions removes that entry only.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        app.swipeDown()
        let market = app.buttons.matching(
            NSPredicate(format: "identifier == 'entryCard' AND label CONTAINS 'Market day'")
        ).firstMatch
        XCTAssertTrue(market.waitForExistence(timeout: 10))
        app.buttons.matching(identifier: "entryActionsButton").element(boundBy: 0).tap()
        let deleteAction = app.buttons["Delete"]
        XCTAssertTrue(deleteAction.waitForExistence(timeout: 5))
        deleteAction.tap()
        let confirm = app.buttons["Delete Entry"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(market.waitForNonExistence(timeout: 10))
        XCTAssertTrue(card.exists)
    }
}
