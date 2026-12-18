import XCTest

/// The entry map and the Places page, with the demo journal of `-uitest-memory -uitest-demo-journal` and a fixed wall
/// clock (Friday 18 December 2026, 21:00 on this iPhone's clock). The demo Immich answers in the app, with the photos'
/// positions.
final class PlacesUITests: XCTestCase {
    private static var now: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)) ?? Date()
    }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-demo-journal", "-uitest-now", String(Self.now.timeIntervalSince1970),
        ]
        app.launch()
        return app
    }

    /// Swipes the reading view up until `element` can be tapped.
    @MainActor
    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<5 where !element.isHittable {
            app.swipeUp()
        }
    }

    @MainActor
    private func mapRows(_ app: XCUIApplication) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: "entryMapRow")
    }

    /// "Market day" has two places: its place card opens the entry map, with a row and "Open in Maps" for each.
    @MainActor
    func testPlaceCardOpensEntryMap() {
        let app = launch()
        let card = app.buttons.matching(
            NSPredicate(format: "identifier == 'entryCard' AND label CONTAINS 'Market day'")
        ).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        card.tap()

        let placeCard = app.buttons["entryPlaceCard"]
        XCTAssertTrue(placeCard.waitForExistence(timeout: 10))
        XCTAssertTrue(placeCard.label.hasPrefix("Place, Pinheiros market"), placeCard.label)
        // The entry has places: no card for its photos.
        XCTAssertFalse(app.buttons["entryPhotoPlacesCard"].exists)
        scrollTo(placeCard, in: app)
        placeCard.tap()

        XCTAssertTrue(app.navigationBars["Places"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["entryMap"].waitForExistence(timeout: 10))
        XCTAssertEqual(mapRows(app).count, 2)
        // Each row reads as one text (name, address), then its button.
        XCTAssertTrue(
            mapRows(app).element(boundBy: 0).staticTexts["Pinheiros market, Rua Pedro Cristi · São Paulo"].exists)
        XCTAssertTrue(
            mapRows(app).element(boundBy: 1).staticTexts["Praça Benedito Calixto, Pinheiros, São Paulo"].exists)
        // Not tapped: it leaves the app.
        XCTAssertTrue(app.buttons["openInMapsButton"].firstMatch.exists)
        XCTAssertEqual(app.buttons.matching(identifier: "openInMapsButton").count, 2)
    }

    /// "First snow in years." has no place: the demo Immich gives the position of one of its photos (the other is gone
    /// from Immich), so a "Places from photos" card shows and opens the entry map with that spot.
    @MainActor
    func testPhotoPlacesCardOpensEntryMap() {
        let app = launch()
        let field = app.searchFields.matching(NSPredicate(format: "placeholderValue == 'Search'")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        field.tap()
        field.typeText("snow")
        let row = app.buttons.matching(identifier: "searchResultRow").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()

        let photoCard = app.buttons["entryPhotoPlacesCard"]
        XCTAssertTrue(photoCard.waitForExistence(timeout: 10))
        XCTAssertEqual(photoCard.label, "Places from photos, 1 place")
        XCTAssertFalse(app.buttons["entryPlaceCard"].exists)
        scrollTo(photoCard, in: app)
        photoCard.tap()

        XCTAssertTrue(app.navigationBars["Places"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["entryMap"].waitForExistence(timeout: 10))
        XCTAssertEqual(mapRows(app).count, 1)
        let spot = mapRows(app).element(boundBy: 0)
        XCTAssertTrue(spot.staticTexts["Photo location, 1 photo"].exists)
        XCTAssertTrue(spot.buttons["openInMapsButton"].exists)
    }

    /// Waits until `element`'s label is `label`.
    @MainActor
    private func waitForLabel(
        _ element: XCUIElement, _ label: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let predicate = NSPredicate(format: "label == %@", label)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let found = XCTWaiter().wait(for: [expectation], timeout: 10)
        XCTAssertEqual(
            found, .completed, "\(element.exists ? element.label : "no element"), not \(label)", file: file, line: line)
    }

    /// The Places page: every entry on one map. Two demo entries have no place and no photo with a position (one of
    /// 2026, one of 2025); "First snow in years." gets a photo pin once the demo Immich answers. A year chip filters, a
    /// pin or a group opens its entries, and a row opens the entry.
    @MainActor
    func testPlacesPage() {
        let app = launch()
        let button = app.buttons["placesButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 15))
        button.tap()

        XCTAssertTrue(app.navigationBars["Places"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["placesMap"].waitForExistence(timeout: 10))
        let unplaced = app.staticTexts["placesUnplacedLine"]
        XCTAssertTrue(unplaced.waitForExistence(timeout: 10))
        waitForLabel(unplaced, "2 entries have no place.")

        app.buttons["placesChip-2025"].tap()
        waitForLabel(unplaced, "1 entry has no place.")
        app.buttons["placesChip-all"].tap()
        waitForLabel(unplaced, "2 entries have no place.")

        let pin = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'placePin' OR identifier == 'placeCluster'")
        ).firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: 10))
        pin.tap()

        XCTAssertTrue(app.descendants(matching: .any)["placeEntriesSheet"].waitForExistence(timeout: 10))
        let row = app.buttons.matching(identifier: "placeEntryRow").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["entryView"].waitForExistence(timeout: 10))
    }
}
