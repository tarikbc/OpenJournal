import XCTest

/// Search (screen 7) with the demo journal of `-uitest-memory -uitest-demo-journal` and a fixed wall clock
/// (Friday 18 December 2026, 21:00 on this iPhone's clock).
final class SearchUITests: XCTestCase {
    private static var now: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)) ?? Date()
    }

    @MainActor
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-demo-journal", "-uitest-now", String(Self.now.timeIntervalSince1970),
        ] + arguments
        app.launch()
        return app
    }

    /// The timeline's search field, by its prompt (the Place sheet's field says "Search places").
    @MainActor
    private func searchField(_ app: XCUIApplication) -> XCUIElement {
        app.searchFields.matching(NSPredicate(format: "placeholderValue == 'Search'")).firstMatch
    }

    @MainActor
    private func rows(_ app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(identifier: "searchResultRow")
    }

    @MainActor
    private func waitForRows(_ app: XCUIApplication, _ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate { _, _ in self.rows(app).count == count }
        let found = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: 10)
        XCTAssertEqual(found, .completed, "\(rows(app).count) rows, not \(count)", file: file, line: line)
    }

    @MainActor
    private func clear(_ field: XCUIElement) {
        let typed = (field.value as? String) ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: typed.count))
    }

    /// Every word must match, accents and capitals do not count, chips filter, a place searches for itself, a row opens
    /// the entry, and Cancel brings the cards back.
    @MainActor
    func testSearchFiltersAndOpensTheEntry() {
        let app = launch()
        let field = searchField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["newEntryButton"].exists)
        field.tap()
        // The note shows in every state, also before the first word.
        XCTAssertTrue(app.staticTexts["Search runs on this iPhone only."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["entryCard"].exists)

        // No accent and no capital: "coração" in "Praia do Félix".
        field.typeText("CORACAO")
        waitForRows(app, 1)
        XCTAssertTrue(rows(app).firstMatch.label.contains("Praia do Félix"), rows(app).firstMatch.label)

        // Five entries are grateful; the chips narrow them.
        clear(field)
        field.typeText("grateful")
        waitForRows(app, 5)
        app.buttons["searchChip-2025"].tap()
        waitForRows(app, 1)
        XCTAssertTrue(rows(app).firstMatch.label.contains("Jantar em casa"), rows(app).firstMatch.label)
        app.buttons["searchChip-photos"].tap()
        waitForRows(app, 0)
        XCTAssertTrue(app.staticTexts["No results for “grateful”"].waitForExistence(timeout: 5))
        app.buttons["searchChip-all"].tap()
        waitForRows(app, 5)
        app.buttons["searchChip-photos"].tap()
        waitForRows(app, 3)
        app.buttons["searchChip-all"].tap()
        waitForRows(app, 5)

        // Every word must match.
        field.typeText(" ana")
        waitForRows(app, 2)

        // A matching place: a tap searches for it.
        clear(field)
        field.typeText("felix")
        let place = app.buttons["searchPlaceRow"]
        XCTAssertTrue(place.waitForExistence(timeout: 10))
        XCTAssertTrue(place.label.contains("Praia do Félix"), place.label)
        place.tap()
        XCTAssertEqual(field.value as? String, "Praia do Félix")
        waitForRows(app, 1)

        // A row opens the reading view; back, the results are still there.
        rows(app).firstMatch.tap()
        XCTAssertTrue(app.staticTexts["entryTitle"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["entryTitle"].label, "Praia do Félix")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        waitForRows(app, 1)

        // Closing the search (the field's close button) brings the cards back, with no query left.
        app.buttons["close"].tap()
        XCTAssertTrue(app.buttons["entryCard"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["Search runs on this iPhone only."].exists)
        XCTAssertTrue(["", "Search"].contains((searchField(app).value as? String) ?? ""))
        // Opened again: no query and no chip from before.
        searchField(app).tap()
        XCTAssertTrue(app.buttons["searchChip-all"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["searchChip-all"].isSelected)
        XCTAssertEqual(rows(app).count, 0)
    }

    /// The lock clears the search: after the unlock the cards show, and the field is empty.
    @MainActor
    func testLockClearsTheSearch() {
        let app = launch(["-uitest-lock-after", "1"])
        let field = searchField(app)
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.tap()
        field.typeText("grateful")
        waitForRows(app, 5)

        XCUIDevice.shared.press(.home)
        sleep(3)
        app.activate()

        XCTAssertTrue(app.buttons["entryCard"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertEqual(rows(app).count, 0)
        XCTAssertFalse(app.staticTexts["Search runs on this iPhone only."].exists)
        let value = (searchField(app).value as? String) ?? ""
        XCTAssertFalse(value.contains("grateful"), value)
    }
}
