import XCTest

/// The Reminders page (More › Settings › Reminders) and a tap on a reminder, with `-uitest-memory` (in-memory
/// notifications, no system prompt) and a fixed wall clock (`-uitest-now`), so the journal day is known.
final class RemindersUITests: XCTestCase {
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    /// Friday 18 December 2026, 21:00 on this iPhone's clock.
    private static let evening = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21))!

    @MainActor
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory", "-uitest-now", String(Self.evening.timeIntervalSince1970)] + arguments
        app.launch()
        return app
    }

    @MainActor
    private func openReminders(_ app: XCUIApplication) {
        let more = app.buttons["moreButton"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        let settings = app.buttons["settingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let reminders = app.buttons["remindersRow"]
        XCTAssertTrue(reminders.waitForExistence(timeout: 5))
        reminders.tap()
        XCTAssertTrue(app.navigationBars["Reminders"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func waitForLabel(_ element: XCUIElement, _ label: String) {
        let predicate = NSPredicate(format: "label == %@", label)
        let result = XCTWaiter().wait(
            for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: 10)
        XCTAssertEqual(result, .completed, "\(element.identifier) is \(element.label)")
    }

    /// The guide, "Test now" on an empty day, and the daily switch with its time.
    @MainActor
    func testGuideTestNowAndDailySwitch() {
        let app = launch()
        openReminders(app)
        let steps = app.staticTexts["remindersSteps"]
        XCTAssertTrue(steps.exists)
        XCTAssertTrue(steps.label.contains("Focus › Sleep › When Turning On"))
        XCTAssertTrue(app.buttons["openShortcutsButton"].exists)

        // Today has no entry: the test reminder is sent.
        app.buttons["remindersTestButton"].tap()
        let result = app.staticTexts["remindersTestResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        waitForLabel(result, "Reminder sent.")

        // The daily reminder is off until it is turned on; then its time shows (22:30 by default).
        let toggle = app.switches["dailyReminderToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(app.datePickers["reminderTimePicker"].exists)
        toggle.switches.firstMatch.tap()
        XCTAssertTrue(app.datePickers["reminderTimePicker"].waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
    }

    /// With today's entry written, "Test now" sends nothing: the app keeps the day marker up to date.
    @MainActor
    func testTestNowIsSilentWhenTodayHasAnEntry() {
        let app = launch(["-uitest-demo-journal"])
        openReminders(app)
        app.buttons["remindersTestButton"].tap()
        let result = app.staticTexts["remindersTestResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        waitForLabel(result, "Today has an entry. No reminder.")
    }

    /// Notifications are off for the app: the switch stays off and the page offers the Settings app.
    @MainActor
    func testNotificationsOffKeepsTheSwitchOff() {
        let app = launch(["-uitest-notifications-off"])
        openReminders(app)
        let toggle = app.switches["dailyReminderToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.switches.firstMatch.tap()
        let note = app.staticTexts["notificationsOffNote"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertEqual(note.label, "Notifications are off for OpenJournal. Turn them on in the Settings app.")
        XCTAssertTrue(app.buttons["notificationSettingsButton"].exists)
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(app.datePickers["reminderTimePicker"].exists)
    }

    /// A tap on the reminder for a day opens a new entry on that day (Today's photos first), after the unlock.
    @MainActor
    func testReminderTapOpensANewEntryOnThatDay() {
        let app = launch(["-uitest-reminder-tap", "2026-12-16"])
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 15))
        XCTAssertEqual(skip.label, "Skip")
        skip.tap()
        let dayButton = app.buttons["entryDayButton"]
        XCTAssertTrue(dayButton.waitForExistence(timeout: 10))
        let day = Self.calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 12))!
        XCTAssertEqual(
            dayButton.label, "Entry day, \(day.formatted(.dateTime.weekday(.wide).day().month(.wide).year()))")
    }
}
