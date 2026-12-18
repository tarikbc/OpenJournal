import XCTest

/// The Stats page, from the calendar's Stats button, with `-uitest-memory` and a fixed wall clock (Friday
/// 18 December 2026, 21:00 on this iPhone's clock).
final class StatsUITests: XCTestCase {
    private static var now: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)) ?? Date()
    }

    @MainActor
    private func launch(_ arguments: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory", "-uitest-now", String(Self.now.timeIntervalSince1970)] + arguments
        app.launch()
        return app
    }

    /// Timeline › Calendar › Stats.
    @MainActor
    private func openStats(_ app: XCUIApplication) {
        let calendarButton = app.buttons["calendarButton"]
        XCTAssertTrue(calendarButton.waitForExistence(timeout: 15))
        calendarButton.tap()
        let statsButton = app.buttons["statsButton"]
        XCTAssertTrue(statsButton.waitForExistence(timeout: 10))
        statsButton.tap()
        XCTAssertTrue(app.navigationBars["Stats"].waitForExistence(timeout: 10))
    }

    /// Swipes the page up until `element` can be tapped.
    @MainActor
    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<12 where !element.isHittable {
            app.swipeUp()
        }
    }

    /// The demo journal: 5 of its 8 entries were written in OpenJournal, 6 places, 2 moods from Apple Journal, and no
    /// entry on 18 December of an earlier year. A place row opens the Places page on that place, with its entries.
    @MainActor
    func testStatsFromCalendar() {
        let app = launch(["-uitest-demo-journal"])
        openStats(app)

        XCTAssertTrue(app.descendants(matching: .any)["statsSummary"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Writing times show after 7 entries written in OpenJournal."].exists)
        let places = app.buttons.matching(identifier: "statsPlaceRow")
        XCTAssertEqual(places.count, 6)
        XCTAssertTrue(app.descendants(matching: .any)["statsMoods"].exists)
        XCTAssertTrue(app.staticTexts["No entries on this day in past years."].exists)

        let first = places.element(boundBy: 0)
        scrollTo(first, in: app)
        first.tap()
        XCTAssertTrue(app.navigationBars["Places"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["placeEntriesSheet"].waitForExistence(timeout: 10))
    }

    /// The demo habit journal: about 850 entries written in OpenJournal, so the writing-time chart shows.
    @MainActor
    func testWritingTimesWithHabitJournal() {
        let app = launch(["-uitest-habit-journal"])
        openStats(app)
        XCTAssertTrue(app.descendants(matching: .any)["statsWritingTimeChart"].waitForExistence(timeout: 10))
    }
}
