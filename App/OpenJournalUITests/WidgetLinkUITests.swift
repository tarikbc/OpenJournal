import XCTest

/// The widgets' link (`openjournal://today`), with `-uitest-memory` and a fixed wall clock (`-uitest-now`), so the
/// journal day is known.
final class WidgetLinkUITests: XCTestCase {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    /// Saturday 19 December 2026, 01:30 on this iPhone's clock: the journal day is still Friday the 18th.
    private static let night = calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 1, minute: 30))!

    /// The link opens a new entry for today's journal day (Today's photos first), like a tap on a reminder.
    @MainActor
    func testTodayLinkOpensANewEntryForToday() {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory", "-uitest-now", String(Self.night.timeIntervalSince1970)]
        app.launch()
        XCTAssertTrue(app.buttons["moreButton"].waitForExistence(timeout: 15))

        app.open(URL(string: "openjournal://today")!)
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 15))
        XCTAssertEqual(skip.label, "Skip")
        skip.tap()
        let dayButton = app.buttons["entryDayButton"]
        XCTAssertTrue(dayButton.waitForExistence(timeout: 10))
        let day = Self.calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12))!
        XCTAssertEqual(
            dayButton.label, "Entry day, \(day.formatted(.dateTime.weekday(.wide).day().month(.wide).year()))")
    }
}
