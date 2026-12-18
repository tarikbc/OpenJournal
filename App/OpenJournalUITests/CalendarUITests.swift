import XCTest

/// The calendar with `-uitest-memory` and a fixed wall clock (`-uitest-now`), so the journal day is known.
final class CalendarUITests: XCTestCase {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    /// A wall time on this iPhone's clock.
    private static func local(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)) ?? Date()
    }

    /// The journal day at `now`, at noon: before 05:00 it is the day before (the app's 5 a.m. rule).
    private static func journalDay(_ now: Date) -> Date {
        let day = calendar.component(.hour, from: now) < 5 ? calendar.date(byAdding: .day, value: -1, to: now)! : now
        return calendar.date(bySettingHour: 12, minute: 0, second: 0, of: day)!
    }

    private static func days(_ offset: Int, from day: Date) -> Date {
        calendar.date(byAdding: .day, value: offset, to: day)!
    }

    /// "yyyy-MM-dd".
    private static func text(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    private static func longTitle(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
    }

    @MainActor
    private func launch(now: Date, _ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory", "-uitest-now", String(now.timeIntervalSince1970)] + arguments
        app.launch()
        return app
    }

    @MainActor
    private func waitForValue(_ element: XCUIElement, _ value: String) {
        let predicate = NSPredicate(format: "value == %@", value)
        let result = XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: 10)
        XCTAssertEqual(result, .completed, "\(element.identifier) is \(String(describing: element.value))")
    }

    /// A tap on an empty day opens Today's photos on that day, then the editor with that day.
    @MainActor
    func testEmptyDayOpensNewEntryOnThatDay() {
        let now = Self.local(2026, 12, 18, 21)
        let app = launch(now: now)
        let today = Self.journalDay(now)
        let target = Self.days(-2, from: today)

        let calendarButton = app.buttons["calendarButton"]
        XCTAssertTrue(calendarButton.waitForExistence(timeout: 15))
        calendarButton.tap()
        let cell = app.buttons["calendarDay-\(Self.text(target))"]
        XCTAssertTrue(cell.waitForExistence(timeout: 10))
        XCTAssertEqual(cell.value as? String, "No entry")
        XCTAssertEqual(cell.label, Self.longTitle(target))
        cell.tap()

        // Today's photos first; Skip writes without photos.
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 10))
        XCTAssertEqual(skip.label, "Skip")
        skip.tap()

        // The editor's date capsule shows the tapped day, not today.
        let dayButton = app.buttons["entryDayButton"]
        XCTAssertTrue(dayButton.waitForExistence(timeout: 10))
        XCTAssertEqual(dayButton.label, "Entry day, \(Self.longTitle(target))")
        let title = app.textFields["entryTitleField"]
        title.tap()
        title.typeText("Filled in later")
        app.buttons["doneButton"].tap()

        // Back on the calendar: the day has its entry, and today is still open.
        XCTAssertTrue(cell.waitForExistence(timeout: 10))
        waitForValue(cell, "1 entry")
        let todayCell = app.buttons["calendarDay-\(Self.text(today))"]
        XCTAssertEqual(todayCell.value as? String, "No entry")
        XCTAssertEqual(todayCell.label, "Today, \(Self.longTitle(today))")
        // The day opens its entry now.
        cell.tap()
        XCTAssertTrue(app.buttons["editEntryButton"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Filled in later"].exists)
    }

    /// At 00:40 the journal day is still the day before: the new entry's day and the calendar's today agree.
    @MainActor
    func testAfterMidnightEntryCountsForTheDayBefore() {
        let now = Self.local(2026, 12, 19, 0, 40)
        let app = launch(now: now)
        let today = Self.journalDay(now)
        XCTAssertEqual(Self.text(today), "2026-12-18")

        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        // The timeline's header names the journal day, not the calendar date.
        let header = app.descendants(matching: .any)["journalHeader"]
        XCTAssertTrue(header.waitForExistence(timeout: 5))
        XCTAssertEqual(header.label, "\(today.formatted(.dateTime.weekday(.wide).day().month(.wide))), Journal")
        plus.tap()
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 10))
        skip.tap()
        let dayButton = app.buttons["entryDayButton"]
        XCTAssertTrue(dayButton.waitForExistence(timeout: 10))
        XCTAssertEqual(dayButton.label, "Entry day, \(Self.longTitle(today))")
        let title = app.textFields["entryTitleField"]
        title.tap()
        title.typeText("After midnight")
        app.buttons["doneButton"].tap()
        XCTAssertTrue(app.staticTexts["After midnight"].waitForExistence(timeout: 10))

        app.buttons["calendarButton"].tap()
        let todayCell = app.buttons["calendarDay-2026-12-18"]
        XCTAssertTrue(todayCell.waitForExistence(timeout: 10))
        XCTAssertEqual(todayCell.label, "Today, \(Self.longTitle(today))")
        waitForValue(todayCell, "1 entry")
        // The calendar date of the clock is a future journal day: empty, and a tap does nothing.
        let clockDay = app.buttons["calendarDay-2026-12-19"]
        XCTAssertEqual(clockDay.value as? String, "No entry")
        XCTAssertFalse(clockDay.isEnabled)
        XCTAssertTrue(app.descendants(matching: .any)["currentStreak"].label.contains("1 day"))
    }

    /// The demo habit journal: three days ago has two entries and two days ago is empty. "Days to fill" links the
    /// empty day to the crowded one, and an entry moves there.
    @MainActor
    func testCrowdedDayEntryMovesToTheEmptyDayNextToIt() {
        let now = Self.local(2026, 12, 18, 21)
        let app = launch(now: now, ["-uitest-habit-journal"])
        let today = Self.journalDay(now)
        let crowded = Self.days(-3, from: today)
        let empty = Self.days(-2, from: today)

        let calendarButton = app.buttons["calendarButton"]
        XCTAssertTrue(calendarButton.waitForExistence(timeout: 15))
        calendarButton.tap()
        let crowdedCell = app.buttons["calendarDay-\(Self.text(crowded))"]
        XCTAssertTrue(crowdedCell.waitForExistence(timeout: 15))
        waitForValue(crowdedCell, "2 entries")

        app.buttons["daysToFillButton"].tap()
        let emptyRow = app.buttons["dayToFill-\(Self.text(empty))"]
        XCTAssertTrue(emptyRow.waitForExistence(timeout: 10))
        let link = app.buttons["crowdedDayLink-\(Self.text(crowded))"]
        XCTAssertTrue(link.exists)
        XCTAssertEqual(link.label, "\(crowded.formatted(.dateTime.weekday(.wide))) has 2 entries")
        link.tap()

        let rows = app.descendants(matching: .any).matching(identifier: "dayEntryRow")
        XCTAssertTrue(rows.element(boundBy: 0).waitForExistence(timeout: 10))
        XCTAssertEqual(rows.count, 2)
        let moves = app.buttons.matching(identifier: "moveEntryButton-\(Self.text(empty))")
        XCTAssertEqual(moves.count, 2)
        moves.element(boundBy: 0).tap()
        // The dialog asks first (its button shows as two nested elements: take the first).
        XCTAssertTrue(app.sheets["Move this entry to \(Self.longTitle(empty))?"].waitForExistence(timeout: 5))
        let confirm = app.buttons.matching(identifier: "confirmMoveButton").firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()

        // One entry stays; the day is no longer crowded.
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 1"), object: rows)
        XCTAssertEqual(XCTWaiter().wait(for: [gone], timeout: 10), .completed)
        XCTAssertEqual(moves.count, 0)

        // The empty day is filled: it leaves "Days to fill", and the calendar shows one entry on each day.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Days to fill"].waitForExistence(timeout: 10))
        XCTAssertFalse(emptyRow.waitForExistence(timeout: 2))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let emptyCell = app.buttons["calendarDay-\(Self.text(empty))"]
        XCTAssertTrue(emptyCell.waitForExistence(timeout: 10))
        waitForValue(emptyCell, "1 entry")
        XCTAssertEqual(crowdedCell.value as? String, "1 entry")
    }
}
