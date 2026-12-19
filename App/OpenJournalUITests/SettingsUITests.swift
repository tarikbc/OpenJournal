import XCTest

/// Settings (screen 8) with `-uitest-memory` (the demo server and Immich) and a fixed wall clock (`-uitest-now`).
final class SettingsUITests: XCTestCase {
    /// Friday 18 December 2026, 21:00 on this iPhone's clock.
    private static var evening: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21))!
    }

    /// The app in British English: the relative time of "Synced …" does not depend on the simulator's language.
    @MainActor
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-uitest-memory", "-uitest-now", String(Self.evening.timeIntervalSince1970)]
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_GB"] + arguments
        app.launch()
        return app
    }

    @MainActor
    private func openSettings(_ app: XCUIApplication) {
        let more = app.buttons["moreButton"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        let settings = app.buttons["settingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
    }

    /// A text whose label holds `text` (a Settings row reads as "<title>, <value>").
    @MainActor
    private func waitForText(_ app: XCUIApplication, _ text: String, timeout: TimeInterval = 10) -> Bool {
        let predicate = NSPredicate(format: "label CONTAINS %@", text)
        return app.staticTexts.matching(predicate).firstMatch.waitForExistence(timeout: timeout)
    }

    /// The statuses, the rows of each section, a new Immich key, and the lock that closes Settings.
    @MainActor
    func testStatusesImmichKeyAndLock() {
        let app = launch(["-uitest-lock-after", "1"])
        openSettings(app)
        let server = app.staticTexts["serverStatusRow"]
        XCTAssertTrue(server.waitForExistence(timeout: 5))
        XCTAssertEqual(server.label, "OpenJournal server, Synced now · Away")
        XCTAssertTrue(waitForText(app, "Connected · Away"))
        XCTAssertTrue(app.staticTexts["Read only"].exists)
        XCTAssertTrue(app.staticTexts["Face ID, Always on"].exists)
        XCTAssertTrue(app.buttons["lockAfterPicker"].exists)
        XCTAssertTrue(app.buttons["appearancePicker"].exists)
        XCTAssertTrue(app.buttons["syncNowRow"].exists)
        XCTAssertTrue(app.buttons["remindersRow"].exists)

        // A new Immich key: checked with Immich, stored, and the page closes.
        app.buttons["immichKeyRow"].tap()
        XCTAssertTrue(app.navigationBars["Immich key"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["The key needs asset.read and asset.view."].exists)
        let save = app.buttons["immichKeySaveButton"]
        XCTAssertFalse(save.isEnabled)
        let field = app.secureTextFields["immichKeyField"]
        field.tap()
        field.typeText("new-demo-key")
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10))
        XCTAssertTrue(waitForText(app, "Connected · Away"))

        // The journal locks in the background: Settings closes with the timeline.
        XCUIDevice.shared.press(.home)
        sleep(3)
        app.activate()
        XCTAssertTrue(app.buttons["newEntryButton"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.navigationBars["Settings"].exists)
        XCTAssertTrue(app.buttons["newEntryButton"].isHittable)
    }

    /// Export as Markdown: "Preparing export…" while it runs (held 5 seconds before the zip), then the share sheet with
    /// the zip; closing it ends the export and the row can start another.
    @MainActor
    func testExportAsMarkdown() {
        let app = launch(["-uitest-demo-journal", "-uitest-export-hold"])
        openSettings(app)
        let row = app.buttons["exportRow"]
        app.swipeUp()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["The export holds your entries as plain text. Keep it in a safe place."].exists)
        row.tap()
        XCTAssertTrue(waitForText(app, "Preparing export…", timeout: 3))
        XCTAssertFalse(row.isEnabled)

        // The share sheet offers the zip, named for the journal day.
        let shareSheet = app.otherElements["ActivityListView"]
        XCTAssertTrue(shareSheet.waitForExistence(timeout: 15))
        // The system sheet shows its caption once its preview loaded.
        let caption = app.otherElements["LP.CaptionBar.TopCaption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 10))
        XCTAssertEqual(caption.label, "OpenJournal-export-2026-12-18")
        // The system sheet can miss a tap while it still loads its preview: tap again while it stays (3 taps at most).
        for _ in 0..<3 where shareSheet.exists {
            app.buttons["header.closeButton"].tap()
            if shareSheet.waitForNonExistence(timeout: 4) { break }
        }
        XCTAssertFalse(shareSheet.exists)
        // The row turns on again once the sheet's close has reached the app: wait for it.
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: row)
        XCTAssertEqual(XCTWaiter().wait(for: [enabled], timeout: 5), .completed, "The export row stays off")
        XCTAssertFalse(app.staticTexts["Preparing export…"].exists)
    }

    /// An export that fails says so, and the row can try again.
    @MainActor
    func testExportFailure() {
        let app = launch(["-uitest-demo-journal", "-uitest-export-fails"])
        openSettings(app)
        let row = app.buttons["exportRow"]
        app.swipeUp()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(waitForText(app, "Could not make the export.", timeout: 5))
        XCTAssertTrue(row.isEnabled)
        XCTAssertFalse(app.otherElements["ActivityListView"].exists)
    }

    /// Face ID is locked after too many tries: the lock screen says how to get it back.
    @MainActor
    func testFaceIDLockoutMessage() {
        let app = launch(["-uitest-face-id-locked"])
        let message = app.staticTexts["lockMessage"]
        XCTAssertTrue(message.waitForExistence(timeout: 15))
        XCTAssertEqual(message.label, "Face ID is locked. Unlock your iPhone with its passcode, then try again.")
        XCTAssertTrue(app.buttons["Unlock with Face ID"].exists)
        XCTAssertFalse(app.buttons["newEntryButton"].exists)
    }
}
