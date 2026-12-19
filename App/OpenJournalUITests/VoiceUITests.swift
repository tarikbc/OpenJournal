import XCTest

/// Dictation with `-uitest-memory`, a fixed clock and language, and the fake transcriber ("-uitest-voice": no
/// microphone, no speech model, no permission prompt). The microphone button opens the voice panel; each finished
/// phrase becomes its own bullet at the cursor; Stop closes the panel; the entry saves the bullets.
final class VoiceUITests: XCTestCase {
    /// 21:00 on 18 December 2026 on this iPhone's clock: the journal day is Friday, 18 December 2026.
    private static var friday: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)) ?? Date()
    }

    @MainActor
    func testDictatedPhrasesBecomeBullets() {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-now", String(Self.friday.timeIntervalSince1970),
            "-AppleLanguages", "(en)", "-AppleLocale", "en_GB",
            "-uitest-voice", "Went to the gym|Lunch with Ana",
        ]
        app.launch()
        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.tap()
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()

        // A new entry: one empty bullet, with the cursor after it.
        let body = app.textViews["entryBodyEditor"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        XCTAssertEqual(body.value as? String, "\n")
        let microphone = app.buttons["editorVoiceButton"]
        XCTAssertTrue(microphone.exists)
        XCTAssertEqual(microphone.label, "Dictate")

        // The panel: "Listening…", the language menu and Stop.
        microphone.tap()
        XCTAssertTrue(app.staticTexts["Listening…"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["voiceLanguageMenu"].exists)
        let stop = app.buttons["voiceStopButton"]
        XCTAssertTrue(stop.exists)

        // Each finished phrase becomes its own bullet; the grey text never goes into the entry.
        let twoBullets = NSPredicate(format: "value == %@", "Went to the gym\nLunch with Ana\n")
        expectation(for: twoBullets, evaluatedWith: body)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(app.buttons["doneButton"].isEnabled)

        // Stop closes the panel; the text stays.
        stop.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Listening…"].exists)
        XCTAssertEqual(body.value as? String, "Went to the gym\nLunch with Ana\n")

        // Saved as two bullets.
        app.buttons["doneButton"].tap()
        XCTAssertTrue(app.staticTexts["• Went to the gym\n• Lunch with Ana"].waitForExistence(timeout: 10))
    }
}
