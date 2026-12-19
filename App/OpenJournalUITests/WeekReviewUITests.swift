import XCTest

/// The calendar's "Week in review" on a Sunday evening (`-uitest-now`), with the demo habit journal: Monday, Tuesday,
/// Wednesday, Thursday (two entries) and Saturday have entries; Friday and Sunday do not.
final class WeekReviewUITests: XCTestCase {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    /// A wall time on this iPhone's clock.
    private static func local(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)) ?? Date()
    }

    @MainActor
    private func launch(now: Date) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-habit-journal", "-uitest-now", String(now.timeIntervalSince1970),
        ]
        app.launch()
        return app
    }

    /// The card shows the week; "Write the weekly review" opens the editor at once (no Today's photos) with the review's
    /// title and lines. Untouched, Done is off and Cancel closes without asking. With a line typed, Done saves it on the
    /// Sunday, and the card counts the day.
    @MainActor
    func testWriteWeeklyReview() {
        // Sunday 20 December 2026, 20:00.
        let app = launch(now: Self.local(2026, 12, 20, 20))
        let calendarButton = app.buttons["calendarButton"]
        XCTAssertTrue(calendarButton.waitForExistence(timeout: 15))
        calendarButton.tap()

        let card = app.descendants(matching: .any)["weekReviewCard"]
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Week in review"].exists)
        XCTAssertTrue(app.staticTexts["5 of 7 days written"].exists)
        let write = app.buttons["writeReviewButton"]
        XCTAssertTrue(write.exists)
        XCTAssertEqual(write.label, "Write the weekly review")
        write.tap()

        // The editor, straight away, on the Sunday.
        let title = app.textFields["entryTitleField"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["todayFinishButton"].exists)
        XCTAssertTrue((title.value as? String ?? "").hasPrefix("Week in review, "), "\(String(describing: title.value))")
        let entry = app.textViews["entryBodyEditor"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        let text = entry.value as? String ?? ""
        XCTAssertTrue(text.contains("Days written: 5 of 7"), text)
        XCTAssertTrue(text.contains("Best moment"), text)
        XCTAssertTrue(text.contains("Next week"), text)
        XCTAssertEqual(
            app.buttons["entryDayButton"].label,
            "Entry day, \(Self.local(2026, 12, 20, 12).formatted(.dateTime.weekday(.wide).day().month(.wide).year()))")
        // Untouched: nothing to keep.
        XCTAssertFalse(app.buttons["doneButton"].isEnabled)
        XCTAssertFalse(app.buttons["editorTemplateButton"].exists)
        app.buttons["cancelButton"].tap()
        XCTAssertTrue(write.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Keep editing"].exists)
        let sundayCell = app.buttons["calendarDay-2026-12-20"]
        XCTAssertEqual(sundayCell.value as? String, "No entry")

        // A line typed: Done saves the review on the Sunday.
        write.tap()
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.typeText("A calm week")
        XCTAssertTrue(app.buttons["doneButton"].isEnabled)
        app.buttons["doneButton"].tap()
        XCTAssertTrue(write.waitForExistence(timeout: 10))
        let predicate = NSPredicate(format: "value == %@", "1 entry")
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: sundayCell)], timeout: 10),
            .completed)
        XCTAssertTrue(app.staticTexts["6 of 7 days written"].waitForExistence(timeout: 10))
    }

    /// On Monday after 05:00 the calendar has no card.
    @MainActor
    func testNoCardOnMonday() {
        let app = launch(now: Self.local(2026, 12, 21, 5, 10))
        let calendarButton = app.buttons["calendarButton"]
        XCTAssertTrue(calendarButton.waitForExistence(timeout: 15))
        calendarButton.tap()
        XCTAssertTrue(app.buttons["calendarDay-2026-12-21"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["weekReviewCard"].exists)
        XCTAssertFalse(app.buttons["writeReviewButton"].exists)
    }
}
