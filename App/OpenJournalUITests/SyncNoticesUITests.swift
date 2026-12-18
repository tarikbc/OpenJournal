import XCTest

/// The sync notices with `-uitest-memory -uitest-sync-notices`: the first sync makes a conflict copy, finds an entry
/// sealed with another key, and the server refuses one entry. A fixed wall clock (`-uitest-now`).
final class SyncNoticesUITests: XCTestCase {
    /// Friday 18 December 2026, 21:00 on this iPhone's clock.
    private static var evening: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21))!
    }

    private static let conflictLine = "1 entry changed on two devices. Both versions are kept."
    private static let unreadableLine = "1 entry cannot be opened on this iPhone. It stays saved."

    @MainActor
    private func card(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == 'entryCard' AND label CONTAINS %@", text)).firstMatch
    }

    @MainActor
    private func notice(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'syncNotice' AND label == %@", text))
            .firstMatch
    }

    /// The timeline's notices and badges, the copy's banner ("Show the other version", "Remove the mark"), the
    /// not-sent note, and Settings › Sync.
    @MainActor
    func testConflictCopyBannerAndNotices() {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-sync-notices", "-uitest-now", String(Self.evening.timeIntervalSince1970),
        ]
        app.launch()

        // The timeline: the notices of the first sync, the copy's badge, the refused entry's badge.
        XCTAssertTrue(notice(app, Self.conflictLine).waitForExistence(timeout: 15))
        XCTAssertTrue(notice(app, Self.unreadableLine).exists)
        let copy = card(app, containing: "Too much farofa")
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertTrue(copy.label.contains("Conflict copy"), copy.label)
        let original = card(app, containing: "with the cousins")
        XCTAssertTrue(original.exists)
        XCTAssertFalse(original.label.contains("Conflict copy"), original.label)
        let ride = card(app, containing: "Bike ride")
        XCTAssertTrue(ride.exists)
        XCTAssertTrue(ride.label.contains("Not sent"), ride.label)
        XCTAssertFalse(ride.label.contains("Not synced"), ride.label)

        // Settings › Sync lists every line.
        app.buttons["moreButton"].tap()
        let settingsButton = app.buttons["settingsButton"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5))
        settingsButton.tap()
        let lines = app.descendants(matching: .any).matching(identifier: "syncNoticesRow").firstMatch
        XCTAssertTrue(lines.waitForExistence(timeout: 5))
        for text in [
            Self.conflictLine, Self.unreadableLine,
            "They were saved by a newer OpenJournal or with another journal key.",
            "1 entry was not sent. OpenJournal tries again at each sync.",
        ] {
            XCTAssertTrue(lines.label.contains(text), lines.label)
        }
        app.buttons["settingsDoneButton"].tap()

        // The refused entry's reading view says so.
        XCTAssertTrue(ride.waitForExistence(timeout: 5))
        if !ride.isHittable { app.swipeUp() }
        ride.tap()
        XCTAssertTrue(
            app.staticTexts["The server did not take this version. OpenJournal tries again at each sync."]
                .waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // The copy's banner: "Show the other version" opens the entry it conflicted with.
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        if !copy.isHittable { app.swipeDown() }
        copy.tap()
        let banner = app.descendants(matching: .any).matching(identifier: "conflictBanner").firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["This entry changed on two devices. OpenJournal kept both versions."].exists)
        app.buttons["showOtherVersionButton"].tap()
        let body = app.staticTexts.matching(identifier: "entryBody").firstMatch
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'with the cousins'")).firstMatch
                .waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["removeConflictMarkButton"].exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // "Remove the mark": the copy is a normal entry; the sync after it clears the timeline's conflict line.
        let remove = app.buttons["removeConflictMarkButton"]
        XCTAssertTrue(remove.waitForExistence(timeout: 10))
        remove.tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 10))
        XCTAssertTrue(body.exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(copy.waitForExistence(timeout: 10))
        XCTAssertTrue(notice(app, Self.conflictLine).waitForNonExistence(timeout: 10))
        XCTAssertTrue(notice(app, Self.unreadableLine).exists)
        XCTAssertFalse(copy.label.contains("Conflict copy"), copy.label)
    }
}
