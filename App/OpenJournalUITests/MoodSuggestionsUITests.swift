import XCTest

/// "Suggest moods" on the demo journal with the fake mood model (`-uitest-mood-ai`, never Apple Intelligence), a fixed
/// clock (Saturday, 19 December 2026, 22:30) and British English. `-uitest-mood-journal` adds two demo entries without
/// a mood: "Morning gym" (the fake is sure: Happy · Fitness) and "Long week" (low confidence, to check: Drained · Work). The demo
/// journal's other six entries without a mood get Calm, to check. `testSheetAndDoneLine` writes on an empty journal.
final class MoodSuggestionsUITests: XCTestCase {
    private static var evening: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 22, minute: 30)) ?? Date()
    }

    /// The demo entries' ids (`DemoJournal`).
    private static let marketDay = "D0000000-0000-4000-8000-000000000001"
    private static let lateSwim = "D0000000-0000-4000-8000-000000000002"
    private static let longWeek = "D0000000-0000-4000-8000-00000000000A"
    private static let morningGym = "D0000000-0000-4000-8000-000000000009"

    @MainActor
    private func launch(_ model: String = "-uitest-mood-ai") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-demo-journal", "-uitest-mood-journal", model, "-uitest-now",
            String(Self.evening.timeIntervalSince1970), "-AppleLanguages", "(en)", "-AppleLocale", "en_GB",
        ]
        app.launch()
        return app
    }

    /// Timeline › Calendar › Stats › Moods › "Suggest moods".
    @MainActor
    private func openFromStats(_ app: XCUIApplication) {
        let calendarButton = app.buttons["calendarButton"]
        XCTAssertTrue(calendarButton.waitForExistence(timeout: 15))
        calendarButton.tap()
        let statsButton = app.buttons["statsButton"]
        XCTAssertTrue(statsButton.waitForExistence(timeout: 10))
        statsButton.tap()
        XCTAssertTrue(app.navigationBars["Stats"].waitForExistence(timeout: 10))
        let suggest = app.buttons["suggestMoodsButton"]
        XCTAssertTrue(suggest.waitForExistence(timeout: 10))
        for _ in 0..<12 where !suggest.isHittable { app.swipeUp() }
        XCTAssertEqual(suggest.label, "Suggest moods")
        suggest.tap()
        XCTAssertTrue(app.navigationBars["Suggest moods"].waitForExistence(timeout: 10))
    }

    /// Settings › Journal › "Suggest moods".
    @MainActor
    private func openFromSettings(_ app: XCUIApplication) {
        let more = app.buttons["moreButton"]
        XCTAssertTrue(more.waitForExistence(timeout: 15))
        more.tap()
        let settings = app.buttons["settingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let row = app.buttons["suggestMoodsRow"]
        for _ in 0..<4 where !(row.exists && row.isHittable) { app.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.navigationBars["Suggest moods"].waitForExistence(timeout: 10))
    }

    /// The summary line, once it says `text`.
    @MainActor
    private func waitForSummary(_ app: XCUIApplication, _ text: String) {
        let summary = app.staticTexts["suggestMoodsSummary"]
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", text), object: summary)
        XCTAssertEqual(XCTWaiter().wait(for: [shown], timeout: 15), .completed, summary.label)
    }

    /// The timeline card whose label holds `title`.
    @MainActor
    private func card(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        let predicate = NSPredicate(format: "identifier == 'entryCard' AND label CONTAINS %@", title)
        let card = app.buttons.matching(predicate).firstMatch
        for _ in 0..<6 where !card.exists { app.swipeUp() }
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        return card
    }

    /// Stats › Moods › "Suggest moods": Start reads the 8 entries without a mood; the sure one is saved and 7 are to
    /// check. Accept saves a row's mood, Change saves the mood sheet's check-in (it opens with the suggestion picked),
    /// Skip leaves the entry as it is. The timeline then shows the moods; Settings › Journal opens the same result.
    @MainActor
    func testSuggestAndReview() {
        let app = launch()
        openFromStats(app)
        let intro =
            "OpenJournal reads entries with no mood on this iPhone and suggests one. Most are saved; you check the unclear ones. Nothing leaves this iPhone."
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == %@", intro)).firstMatch.exists)
        app.buttons["suggestMoodsStart"].tap()
        waitForSummary(app, "1 saved · 7 to check · 0 skipped")

        // A row: the day, the title, the proposed mood.
        let row = app.descendants(matching: .any)["reviewRow-\(Self.longWeek)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(row.staticTexts["Long week"].exists)
        XCTAssertTrue(row.staticTexts.matching(NSPredicate(format: "label CONTAINS '16 December 2026'")).firstMatch.exists)
        XCTAssertTrue(
            row.descendants(matching: .any).matching(NSPredicate(format: "label == 'Mood: Drained · Work'")).firstMatch
                .exists)
        let accept = app.buttons["reviewAccept-\(Self.longWeek)"]
        XCTAssertEqual(accept.label, "Accept")
        accept.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        waitForSummary(app, "2 saved · 6 to check · 0 skipped")

        // Change: the mood sheet, a new check-in with Calm picked.
        let change = app.buttons["reviewChange-\(Self.marketDay)"]
        XCTAssertEqual(change.label, "Change")
        change.tap()
        XCTAssertTrue(app.sliders["moodValenceSlider"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["moodValenceTitle"].label, "Neutral")
        XCTAssertTrue(app.buttons["moodLabel-calm"].isSelected)
        XCTAssertFalse(app.buttons["moodRemoveButton"].exists)
        let save = app.buttons["moodSaveButton"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(app.sliders["moodValenceSlider"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["reviewRow-\(Self.marketDay)"].waitForNonExistence(timeout: 5))
        waitForSummary(app, "3 saved · 5 to check · 0 skipped")

        let skip = app.buttons["reviewSkip-\(Self.lateSwim)"]
        XCTAssertEqual(skip.label, "Skip")
        skip.tap()
        XCTAssertTrue(app.descendants(matching: .any)["reviewRow-\(Self.lateSwim)"].waitForNonExistence(timeout: 5))
        waitForSummary(app, "3 saved · 4 to check · 1 skipped")

        // Suggest moods › Stats › Calendar › the timeline.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Stats"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["statsButton"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["calendarButton"].waitForExistence(timeout: 10))
        XCTAssertTrue(card(app, "Market day").label.contains("Mood: Calm"))
        XCTAssertTrue(card(app, "Morning gym").label.contains("Mood: Happy"))
        let swim = card(app, "Late swim")
        XCTAssertFalse(swim.label.contains("Mood:"), swim.label)
        XCTAssertTrue(card(app, "Long week").label.contains("Mood: Drained"))

        // Settings › Journal opens the same run.
        openFromSettings(app)
        waitForSummary(app, "3 saved · 4 to check · 1 skipped")
    }

    /// Read before the answer. A tap on a review row opens the entry as the reading view shows it, with the suggested
    /// mood and Accept, Change, Skip at the bottom; Accept closes it and the row goes. "Read" opens another row (with its
    /// photos and places); Change there opens the mood sheet over it with the suggestion picked, and Save closes both.
    /// "Saved automatically" lists the sure one; a tap opens it with Keep, Change and Undo, and Undo takes its mood away.
    @MainActor
    func testReadAndUndo() {
        let app = launch()
        openFromStats(app)
        app.buttons["suggestMoodsStart"].tap()
        waitForSummary(app, "1 saved · 7 to check · 0 skipped")
        XCTAssertTrue(app.staticTexts["suggestMoodsToCheck"].exists)

        // A tap on the row itself (not on its buttons).
        let row = app.descendants(matching: .any)["reviewRow-\(Self.longWeek)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.staticTexts["Long week"].tap()
        let body = app.staticTexts["entryBody"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        XCTAssertTrue(body.label.hasPrefix("So tired after the long week at the office."), body.label)
        XCTAssertEqual(app.staticTexts["entryTitle"].label, "Long week")
        let mood = app.descendants(matching: .any)["moodReadingMood"]
        XCTAssertTrue(mood.label.contains("Suggested mood"), mood.label)
        XCTAssertTrue(mood.label.contains("Mood: Drained · Work"), mood.label)
        let accept = app.buttons["moodReadingAccept"]
        XCTAssertEqual(accept.label, "Accept")
        XCTAssertEqual(app.buttons["moodReadingChange"].label, "Change")
        XCTAssertEqual(app.buttons["moodReadingSkip"].label, "Skip")
        XCTAssertFalse(app.descendants(matching: .any)["moodReadingChanged"].exists)
        attach(app, "moodreview-reading")
        accept.tap()
        XCTAssertTrue(body.waitForNonExistence(timeout: 5))
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        waitForSummary(app, "2 saved · 6 to check · 0 skipped")

        // "Read" (the button VoiceOver finds): Change opens the mood sheet over the entry; Save closes both.
        let read = app.buttons["reviewRead-\(Self.marketDay)"]
        XCTAssertEqual(read.label, "Read")
        read.tap()
        let title = app.staticTexts["entryTitle"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertEqual(title.label, "Market day")
        XCTAssertTrue(app.staticTexts["entryBody"].label.contains("Slow walk through the Saturday market."))
        attach(app, "moodreview-reading-photos")
        app.buttons["moodReadingChange"].tap()
        XCTAssertTrue(app.sliders["moodValenceSlider"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["moodLabel-calm"].isSelected)
        XCTAssertFalse(app.buttons["moodRemoveButton"].exists)
        app.buttons["moodSaveButton"].tap()
        XCTAssertTrue(app.sliders["moodValenceSlider"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["reviewRow-\(Self.marketDay)"].waitForNonExistence(timeout: 5))
        waitForSummary(app, "3 saved · 5 to check · 0 skipped")

        // Saved automatically: the sure one, read, then Undo.
        let saved = app.buttons["savedRow-\(Self.morningGym)"]
        for _ in 0..<10 where !(saved.exists && saved.isHittable) { app.swipeUp() }
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["suggestMoodsSavedHeader"].exists)
        XCTAssertTrue(saved.label.contains("Morning gym"), saved.label)
        XCTAssertTrue(saved.label.contains("Mood: Happy · Fitness"), saved.label)
        attach(app, "moodreview-saved")
        saved.tap()
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        XCTAssertTrue(body.label.hasPrefix("Early session at the gym before work."), body.label)
        XCTAssertTrue(mood.label.contains("Saved automatically"), mood.label)
        XCTAssertEqual(app.buttons["moodReadingKeep"].label, "Keep")
        XCTAssertEqual(app.buttons["moodReadingChange"].label, "Change")
        let undo = app.buttons["moodReadingUndo"]
        XCTAssertEqual(undo.label, "Undo")
        attach(app, "moodreview-reading-saved")
        undo.tap()
        XCTAssertTrue(body.waitForNonExistence(timeout: 5))
        XCTAssertTrue(saved.waitForNonExistence(timeout: 5))
        let summary = app.staticTexts["suggestMoodsSummary"]
        for _ in 0..<10 where !(summary.exists && summary.isHittable) { app.swipeDown() }
        waitForSummary(app, "2 saved · 5 to check · 1 skipped")

        // The timeline: the gym entry has no mood again; the read ones have theirs.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["Stats"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["statsButton"].waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["calendarButton"].waitForExistence(timeout: 10))
        let gym = card(app, "Morning gym")
        XCTAssertFalse(gym.label.contains("Mood:"), gym.label)
        XCTAssertTrue(card(app, "Long week").label.contains("Mood: Drained"))
        XCTAssertTrue(card(app, "Market day").label.contains("Mood: Calm"))
    }

    /// A screenshot of the app, kept with the test result.
    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// A slow model: the page shows the progress and Stop; Stop ends the run at once and shows what it did so far and
    /// what it did not read. Start then goes on with the entries not read, and the run ends with the same result as a
    /// run with no Stop.
    @MainActor
    func testStopARun() {
        let app = launch("-uitest-mood-ai-slow")
        openFromSettings(app)
        app.buttons["suggestMoodsStart"].tap()
        let progress = app.staticTexts["suggestMoodsProgress"]
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertTrue(progress.label.hasPrefix("Reading "), progress.label)
        XCTAssertTrue(progress.label.hasSuffix(" of 8…"), progress.label)
        let stop = app.buttons["suggestMoodsStop"]
        XCTAssertEqual(stop.label, "Stop")
        stop.tap()
        let summary = app.staticTexts["suggestMoodsSummary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertNotNil(
            summary.label.range(of: #"^Stopped · \d saved · \d to check · [1-8] not read$"#, options: .regularExpression),
            summary.label)
        XCTAssertFalse(progress.exists)

        let start = app.buttons["suggestMoodsStart"]
        XCTAssertTrue(start.exists)
        start.tap()
        XCTAssertTrue(progress.waitForExistence(timeout: 5))
        XCTAssertTrue(progress.label.hasSuffix(" of 8…"), progress.label)
        let ended = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "1 saved · 7 to check · 0 skipped"), object: summary)
        XCTAssertEqual(XCTWaiter().wait(for: [ended], timeout: 30), .completed, summary.label)
    }

    /// While writing, on an empty journal with the slow fake model (each answer after 3 seconds). The mood sheet of an
    /// entry with no mood says "Suggesting a mood…", then shows the model's mood picked; Cancel keeps no mood, and the
    /// entry counts as offered: Done shows no line for it. Another entry, with no sheet, is offered after Done: "×"
    /// takes the line away and adds nothing, and the same entry, edited and Done again, is not offered again. "Add" on a
    /// third entry's line saves its mood, and its card shows it.
    @MainActor
    func testSheetAndDoneLine() {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-mood-ai-slow", "3", "-uitest-now", String(Self.evening.timeIntervalSince1970),
            "-AppleLanguages", "(en)", "-AppleLocale", "en_GB",
        ]
        app.launch()

        newEntry(app, text: "Went to the gym before work and felt strong all day long.")
        let moodButton = app.buttons["editorMoodButton"]
        moodButton.tap()
        let suggesting = app.staticTexts["moodSuggesting"]
        XCTAssertTrue(suggesting.waitForExistence(timeout: 5))
        XCTAssertEqual(suggesting.label, "Suggesting a mood…")
        XCTAssertTrue(suggesting.waitForNonExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["moodValenceTitle"].label, "Pleasant")
        XCTAssertTrue(app.buttons["moodLabel-happy"].isSelected)
        XCTAssertTrue(app.buttons["moodAssociation-fitness"].isSelected)
        XCTAssertTrue(app.buttons["moodSaveButton"].isEnabled)
        XCTAssertFalse(app.buttons["moodRemoveButton"].exists)
        app.buttons["moodCancelButton"].tap()
        XCTAssertTrue(app.sliders["moodValenceSlider"].waitForNonExistence(timeout: 5))
        XCTAssertEqual(moodButton.value as? String ?? "", "")

        // The sheet showed its suggestion: Done offers no line (the slow model would answer in 3 seconds).
        app.buttons["doneButton"].tap()
        XCTAssertTrue(app.buttons["newEntryButton"].waitForExistence(timeout: 10))
        let line = app.descendants(matching: .any)["moodDoneLine"]
        XCTAssertFalse(line.waitForExistence(timeout: 6))
        let gym = card(app, "gym")
        XCTAssertFalse(gym.label.contains("Mood:"), gym.label)

        newEntry(app, text: "So tired after the meetings that ran late again at the office.")
        app.buttons["doneButton"].tap()
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        XCTAssertTrue(line.staticTexts["Add mood: Drained · Work?"].exists)
        XCTAssertEqual(app.buttons["moodDoneAdd"].label, "Add")
        let dismiss = app.buttons["moodDoneDismiss"]
        XCTAssertEqual(dismiss.label, "Dismiss")
        XCTAssertGreaterThanOrEqual(dismiss.frame.width, 44)
        XCTAssertGreaterThanOrEqual(dismiss.frame.height, 44)
        dismiss.tap()
        XCTAssertTrue(line.waitForNonExistence(timeout: 5))
        let tired = card(app, "tired")
        XCTAssertFalse(tired.label.contains("Mood:"), tired.label)

        // The same entry, edited and Done again: no second line.
        tired.tap()
        let edit = app.buttons["editEntryButton"]
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        edit.tap()
        let body = app.textViews["entryBodyEditor"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        body.tap()
        body.typeText(" Then home.")
        app.buttons["doneButton"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["newEntryButton"].waitForExistence(timeout: 10))
        XCTAssertFalse(line.waitForExistence(timeout: 6))

        newEntry(app, text: "A slow walk by the river in the evening with nothing much to think about.")
        app.buttons["doneButton"].tap()
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        XCTAssertTrue(line.staticTexts["Add mood: Calm?"].exists)
        app.buttons["moodDoneAdd"].tap()
        XCTAssertTrue(line.waitForNonExistence(timeout: 5))
        XCTAssertTrue(card(app, "river").label.contains("Mood: Calm"), card(app, "river").label)
        XCTAssertFalse(card(app, "tired").label.contains("Mood:"), card(app, "tired").label)
        XCTAssertFalse(card(app, "gym").label.contains("Mood:"), card(app, "gym").label)
    }

    /// A journal with no moods: Stats still shows the Moods section, with only "Suggest moods". A new run with no entry
    /// left to read says so.
    @MainActor
    func testStatsWithNoMoods() {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-mood-ai", "-uitest-now", String(Self.evening.timeIntervalSince1970),
            "-AppleLanguages", "(en)", "-AppleLocale", "en_GB",
        ]
        app.launch()
        newEntry(app, text: "A slow walk by the river in the evening with nothing much to think about.")
        app.buttons["doneButton"].tap()
        let line = app.descendants(matching: .any)["moodDoneLine"]
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        app.buttons["moodDoneDismiss"].tap()
        XCTAssertTrue(line.waitForNonExistence(timeout: 5))

        let calendarButton = app.buttons["calendarButton"]
        XCTAssertTrue(calendarButton.waitForExistence(timeout: 10))
        calendarButton.tap()
        let statsButton = app.buttons["statsButton"]
        XCTAssertTrue(statsButton.waitForExistence(timeout: 10))
        statsButton.tap()
        XCTAssertTrue(app.navigationBars["Stats"].waitForExistence(timeout: 10))
        let suggest = app.buttons["suggestMoodsButton"]
        XCTAssertTrue(suggest.waitForExistence(timeout: 10))
        for _ in 0..<12 where !suggest.isHittable { app.swipeUp() }
        XCTAssertTrue(app.descendants(matching: .any)["statsMoods"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["statsMoodRow"].exists)
        XCTAssertFalse(app.staticTexts["From your moods and Apple Journal's mood data."].exists)
        suggest.tap()
        XCTAssertTrue(app.navigationBars["Suggest moods"].waitForExistence(timeout: 10))

        app.buttons["suggestMoodsStart"].tap()
        waitForSummary(app, "0 saved · 1 to check · 0 skipped")
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'reviewAccept-'")).firstMatch.tap()
        waitForSummary(app, "1 saved · 0 to check · 0 skipped")
        app.buttons["suggestMoodsStart"].tap()
        waitForSummary(app, "Every entry has a mood.")
    }

    /// "+", Skip in Today's photos, then `text` in the new entry's body.
    @MainActor
    private func newEntry(_ app: XCUIApplication, text: String) {
        let plus = app.buttons["newEntryButton"]
        XCTAssertTrue(plus.waitForExistence(timeout: 15))
        plus.tap()
        let skip = app.buttons["todayFinishButton"]
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()
        let body = app.textViews["entryBodyEditor"]
        XCTAssertTrue(body.waitForExistence(timeout: 5))
        body.tap()
        body.typeText(text)
    }

    /// Apple Intelligence off: the page says how to turn it on, and nothing else.
    @MainActor
    func testAppleIntelligenceOff() {
        let app = launch("-uitest-mood-ai-off")
        openFromSettings(app)
        let message = app.staticTexts["suggestMoodsUnavailable"]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertEqual(
            message.label, "Turn on Apple Intelligence in Settings › Apple Intelligence & Siri to suggest moods.")
        XCTAssertFalse(app.buttons["suggestMoodsStart"].exists)
    }
}
