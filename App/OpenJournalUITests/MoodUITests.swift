import XCTest

/// The editor's mood check-in on the demo journal (`-uitest-your-day`, a fixed clock, British English): the toolbar's
/// Mood opens the sheet, a check-in saved there shows as the entry's mood chip, and "Remove mood" takes it out again.
/// "Save moods to Apple Health" stays off: nothing goes to Health.
final class MoodUITests: XCTestCase {
    /// 22:30 on 19 December 2026 on this iPhone's clock: the journal day is Saturday, 19 December 2026.
    private static var evening: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 22, minute: 30)) ?? Date()
    }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-your-day", "-uitest-now", String(Self.evening.timeIntervalSince1970),
            "-AppleLanguages", "(en)", "-AppleLocale", "en_GB",
        ]
        app.launch()
        return app
    }

    /// "+", then Skip in Today's photos: the editor of a new entry for the day.
    @MainActor
    private func newEntry(_ app: XCUIApplication) {
        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.tap()
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()
        XCTAssertTrue(app.textFields["entryTitleField"].waitForExistence(timeout: 5))
    }

    /// Swipes the sheet up (it grows to full height first, then scrolls) until `element` can be tapped.
    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        var tries = 0
        while !element.isHittable && tries < 6 {
            app.scrollViews.firstMatch.swipeUp(velocity: .slow)
            tries += 1
        }
        XCTAssertTrue(element.isHittable)
    }

    /// The toolbar's Mood, then the sheet: Pleasant on the slider, Happy and Friends, Save. The editor's Mood button
    /// then says the mood.
    @MainActor
    private func checkIn(_ app: XCUIApplication) {
        let moodButton = app.buttons["editorMoodButton"]
        XCTAssertTrue(moodButton.waitForExistence(timeout: 5))
        XCTAssertEqual(moodButton.label, "Mood")
        moodButton.tap()

        let slider = app.sliders["moodValenceSlider"]
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        let title = app.staticTexts["moodValenceTitle"]
        XCTAssertEqual(title.label, "Neutral")
        XCTAssertTrue(app.navigationBars["How did the day feel?"].exists)
        XCTAssertTrue(app.staticTexts["What describes this feeling?"].exists)
        // A new check-in can be saved as it opens (Neutral).
        let save = app.buttons["moodSaveButton"]
        XCTAssertTrue(save.isEnabled)
        XCTAssertFalse(app.buttons["moodRemoveButton"].exists)

        // From the middle (Neutral) to step 6 of 7 (Pleasant).
        let thumb = slider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        thumb.press(forDuration: 0.2, thenDragTo: slider.coordinate(withNormalizedOffset: CGVector(dx: 0.83, dy: 0.5)))
        XCTAssertEqual(title.label, "Pleasant")
        XCTAssertTrue(save.isEnabled)

        let happy = app.buttons["moodLabel-happy"]
        reveal(happy, in: app)
        XCTAssertFalse(happy.isSelected)
        happy.tap()
        XCTAssertTrue(happy.isSelected)
        let friends = app.buttons["moodAssociation-friends"]
        reveal(friends, in: app)
        friends.tap()
        XCTAssertTrue(friends.isSelected)
        XCTAssertTrue(app.staticTexts["What's having the biggest impact?"].exists)

        save.tap()
        XCTAssertTrue(slider.waitForNonExistence(timeout: 5))
        XCTAssertEqual(moodButton.value as? String, "Happy · Friends")
    }

    /// A check-in from the toolbar is the entry's mood: after Done, the timeline card shows "Mood: Happy".
    @MainActor
    func testMoodFromToolbarShowsChip() {
        let app = launch()
        newEntry(app)
        checkIn(app)

        let body = app.textViews["entryBodyEditor"]
        body.tap()
        body.typeText("x")
        app.buttons["doneButton"].tap()

        let card = app.buttons.matching(identifier: "entryCard").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertTrue(card.label.contains("Mood: Happy"), card.label)
    }

    /// The entry's mood opens in the sheet with its words picked; "Remove mood" takes it out, and after Done the entry
    /// has no mood chip.
    @MainActor
    func testRemoveMood() {
        let app = launch()
        newEntry(app)
        checkIn(app)
        // Text too, so the entry is still something to keep once its mood is removed.
        let body = app.textViews["entryBodyEditor"]
        body.tap()
        body.typeText("x")
        app.buttons["doneButton"].tap()

        let card = app.buttons.matching(identifier: "entryCard").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertTrue(card.label.contains("Mood: Happy"), card.label)
        card.tap()
        let edit = app.buttons["editEntryButton"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        let chip = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Mood: '"))
        XCTAssertTrue(chip.firstMatch.exists)
        edit.tap()

        let moodButton = app.buttons["editorMoodButton"]
        XCTAssertTrue(moodButton.waitForExistence(timeout: 10))
        XCTAssertEqual(moodButton.value as? String, "Happy · Friends")
        moodButton.tap()
        XCTAssertTrue(app.sliders["moodValenceSlider"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["moodValenceTitle"].label, "Pleasant")
        XCTAssertFalse(app.buttons["moodSaveButton"].isEnabled)
        let remove = app.buttons["moodRemoveButton"]
        XCTAssertTrue(remove.exists)
        XCTAssertEqual(remove.label, "Remove mood")
        remove.tap()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 5))
        XCTAssertEqual(moodButton.value as? String ?? "", "")

        app.buttons["doneButton"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        XCTAssertFalse(chip.firstMatch.exists)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertFalse(card.label.contains("Mood:"), card.label)
    }
}
