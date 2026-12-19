import XCTest

/// The editor's "Your day" card on the demo Health, calendar and photo places (`-uitest-your-day`: not asked yet), with
/// a fixed clock and British English: "Show my day" shows the day's tiles, a tap adds a tile or a place to the entry, a
/// prompt and a workout's bullet go into the text, "Not now" hides the card until Settings turns it on, the collapsed
/// state is remembered, and a denied calendar and a day without Health data show their notes.
final class YourDayUITests: XCTestCase {
    /// 22:30 on 19 December 2026 on this iPhone's clock: the journal day is Saturday, 19 December 2026.
    private static var evening: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 22, minute: 30)) ?? Date()
    }

    @MainActor
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-uitest-memory", "-uitest-your-day", "-uitest-now", String(Self.evening.timeIntervalSince1970),
            "-AppleLanguages", "(en)", "-AppleLocale", "en_GB",
        ] + arguments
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

    /// "Show my day" in the card's intro, then the day's tiles.
    @MainActor
    private func showMyDay(_ app: XCUIApplication) {
        let show = app.buttons["yourDayShowButton"]
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        show.tap()
        XCTAssertTrue(item(app, "sleep").waitForExistence(timeout: 10))
        XCTAssertFalse(show.exists)
    }

    @MainActor
    private func item(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.buttons["yourDayItem-\(id)"]
    }

    /// A text with this label (a query by label: a long text is too long for a subscript).
    @MainActor
    private func text(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    @MainActor
    private func card(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["yourDayCard"]
    }

    /// A tap adds the sleep tile and a photo place to the entry; the saved entry shows the sleep as an extra and the
    /// place.
    @MainActor
    func testShowMyDayAddsSleepAndPlace() {
        let app = launch()
        newEntry(app)
        XCTAssertTrue(text(
            app,
            "See this day's sleep, stress, mood, movement, events and photo places. Tap one to add it to the entry. "
                + "Health and calendar data stay on this iPhone."
        ).waitForExistence(timeout: 10))
        // Nothing to keep yet: the card adds nothing by itself.
        showMyDay(app)
        XCTAssertFalse(app.buttons["doneButton"].isEnabled)
        // The stress estimate replaces the heart tile.
        let stress = app.buttons["stressTile"]
        XCTAssertTrue(stress.exists)
        XCTAssertEqual(stress.label, "Stress: Elevated, an estimate")
        XCTAssertFalse(item(app, "heart").exists)

        let sleep = item(app, "sleep")
        XCTAssertTrue(sleep.label.contains("6 h 5 min"), sleep.label)
        XCTAssertEqual(sleep.value as? String, "Not added")
        sleep.tap()
        XCTAssertEqual(sleep.value as? String, "Added")
        XCTAssertTrue(app.buttons["doneButton"].isEnabled)

        let place = app.buttons["yourDayPlace-0"]
        XCTAssertTrue(place.waitForExistence(timeout: 5))
        XCTAssertEqual(place.label, "Place: Ibirapuera Park, from photos")
        place.tap()
        XCTAssertEqual(place.value as? String, "Added")
        XCTAssertTrue(app.buttons["Remove place Ibirapuera Park"].waitForExistence(timeout: 5))

        // Saved, then opened: the sleep is an extra, and the place shows on the map card or as a chip.
        app.buttons["doneButton"].tap()
        let entry = app.buttons.matching(identifier: "entryCard").firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        let extra = app.descendants(matching: .any).matching(identifier: "entryExtra").firstMatch
        XCTAssertTrue(extra.waitForExistence(timeout: 10))
        XCTAssertTrue(extra.label.hasPrefix("Sleep: 6 h 5 min asleep, less than usual · "), extra.label)
        let placeCard = app.descendants(matching: .any)["entryPlaceCard"]
        let placeChip = app.descendants(matching: .any)["entryPlaceChip"]
        XCTAssertTrue(placeCard.exists || placeChip.exists)
    }

    /// The stress tile opens its sheet: the level, each reason with the day's value next to the usual one, the days it
    /// is based on, and the line that it is not a medical value. Opening it adds nothing; "Add to entry" adds the
    /// estimate, and the saved entry shows it.
    @MainActor
    func testStressTileAndSheet() {
        let app = launch()
        newEntry(app)
        showMyDay(app)
        let tile = app.buttons["stressTile"]
        XCTAssertTrue(tile.waitForExistence(timeout: 10))
        XCTAssertEqual(tile.label, "Stress: Elevated, an estimate")
        // VoiceOver reads the reason that drives the level as the tile's value.
        XCTAssertEqual(tile.value as? String, "HRV 12% below your normal")

        tile.tap()
        let sheet = app.descendants(matching: .any)["stressDetail"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Stress"].exists)
        XCTAssertEqual(app.staticTexts["stressLevel"].label, "Elevated")
        // Each reason with the day's value and the usual one (the wrist temperature only as its change).
        let factors = app.descendants(matching: .any).matching(identifier: "stressFactor")
        XCTAssertEqual(
            factors.allElementsBoundByIndex.map(\.label),
            [
                "HRV 12% below your normal. HRV 46 ms · usual 52 ms",
                "Resting heart rate +3 bpm. Resting 59 bpm · usual 56 bpm",
                "Slept 6 h 5 min, 1 h 25 min less than usual. Sleep 6 h 5 min · usual 7 h 30 min",
                "Wrist temperature +0.1 °C",
                "Breathing rate +0.4 per minute. Breathing 15.4 per minute · usual 15.0",
            ])
        XCTAssertTrue(text(app, "Based on 19 Nov 2026 to 18 Dec 2026").exists)
        XCTAssertTrue(text(app, "An estimate for your journal, not a medical value.").exists)
        // Opening it changed nothing: the entry is still nothing to keep.
        app.buttons["stressDetailDoneButton"].tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["doneButton"].isEnabled)

        tile.tap()
        let add = app.buttons["stressAddButton"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        XCTAssertEqual(add.label, "Add to entry")
        add.tap()
        XCTAssertEqual(add.label, "Remove from entry")
        app.buttons["stressDetailDoneButton"].tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5))
        XCTAssertEqual(tile.value as? String, "HRV 12% below your normal, Added")
        XCTAssertTrue(app.buttons["doneButton"].isEnabled)

        // Saved, then opened: the stress estimate is an extra.
        app.buttons["doneButton"].tap()
        let entry = app.buttons.matching(identifier: "entryCard").firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        let extra = app.descendants(matching: .any).matching(identifier: "entryExtra").firstMatch
        XCTAssertTrue(extra.waitForExistence(timeout: 10))
        XCTAssertEqual(extra.label, "Stress: Elevated · HRV \u{2212}12% · resting HR +3 bpm · sleep 6 h 5 min")
    }

    /// A prompt goes into the text as a line and leaves the row; a workout's "Add as a bullet" adds it as a bullet.
    @MainActor
    func testPromptAndBulletGoIntoText() {
        let app = launch()
        newEntry(app)
        showMyDay(app)

        let prompt = app.buttons["yourDayPrompt-0"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        XCTAssertEqual(prompt.label, "You slept 6 h 5 min, less than usual. How did the day feel?")
        prompt.tap()
        let body = app.textViews["entryBodyEditor"]
        let text = { body.value as? String ?? "" }
        XCTAssertTrue(text().contains("You slept 6 h 5 min, less than usual. How did the day feel?"), text())
        XCTAssertTrue(prompt.waitForNonExistence(timeout: 5))

        let workout = item(app, "workout-demo-run")
        XCTAssertTrue(workout.exists)
        workout.press(forDuration: 1.2)
        let bullet = app.buttons["yourDayBullet-workout-demo-run"]
        XCTAssertTrue(bullet.waitForExistence(timeout: 5))
        XCTAssertEqual(bullet.label, "Add as a bullet")
        bullet.tap()
        XCTAssertTrue(text().contains("Running 5.2 km"), text())
        // A bullet is not tracked: the tile is still not added.
        XCTAssertEqual(workout.value as? String, "Not added")
    }

    /// "Not now" hides the card; Settings › Your day turns it on again, and the next entry shows the tiles without the
    /// intro.
    @MainActor
    func testNotNowHidesAndSettingsBringsBack() {
        let app = launch()
        newEntry(app)
        XCTAssertTrue(card(app).waitForExistence(timeout: 10))
        let notNow = app.buttons["yourDayNotNowButton"]
        XCTAssertTrue(notNow.waitForExistence(timeout: 5))
        notNow.tap()
        XCTAssertTrue(card(app).waitForNonExistence(timeout: 5))
        // Nothing changed: Cancel closes at once.
        app.buttons["cancelButton"].tap()

        let more = app.buttons["moreButton"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
        let settings = app.buttons["settingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let row = app.buttons["yourDayRow"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let toggle = app.switches["yourDayToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.label, "Show Your day in the editor")
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertTrue(text(
            app,
            "Sleep, stress, mood, movement and workouts come from Apple Health; events from your calendars; places "
                + "from your photos. They stay on this iPhone. Only what you tap goes into an entry, encrypted with it. "
                + "Health and Calendar access can be changed in the iPhone's Settings. Moods you check in go to "
                + "Apple Health only when \"Save moods to Apple Health\" is on."
        ).exists)
        toggle.switches.firstMatch.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        // Moods go to Health only after this switch; the demo Health allows it when asked.
        let moods = app.switches["moodToHealthToggle"]
        XCTAssertTrue(moods.exists)
        XCTAssertEqual(moods.label, "Save moods to Apple Health")
        XCTAssertEqual(moods.value as? String, "0")
        moods.switches.firstMatch.tap()
        let on = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"), object: moods)
        XCTAssertEqual(XCTWaiter.wait(for: [on], timeout: 5), .completed)
        XCTAssertFalse(app.staticTexts["moodToHealthDenied"].exists)
        // Back to Settings (the timeline's bar is still in the tree behind the sheet), then Done.
        app.navigationBars["Your day"].buttons.element(boundBy: 0).tap()
        let done = app.buttons["settingsDoneButton"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        done.tap()

        newEntry(app)
        XCTAssertTrue(item(app, "sleep").waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["yourDayShowButton"].exists)
    }

    /// The header collapses the card (no tiles); the next entry's card is still collapsed, and the header opens it.
    @MainActor
    func testCollapseIsRemembered() {
        let app = launch()
        newEntry(app)
        showMyDay(app)
        let header = app.buttons["yourDayHeader"]
        XCTAssertEqual(header.value as? String, "Expanded")
        header.tap()
        XCTAssertEqual(header.value as? String, "Collapsed")
        XCTAssertTrue(item(app, "sleep").waitForNonExistence(timeout: 5))
        app.buttons["cancelButton"].tap()

        newEntry(app)
        XCTAssertTrue(header.waitForExistence(timeout: 10))
        XCTAssertEqual(header.value as? String, "Collapsed")
        XCTAssertFalse(item(app, "sleep").exists)
        header.tap()
        XCTAssertEqual(header.value as? String, "Expanded")
        XCTAssertTrue(item(app, "sleep").waitForExistence(timeout: 10))
    }

    /// A denied calendar: one note with "Open Settings", and no event tiles.
    @MainActor
    func testCalendarDeniedShowsNote() {
        let app = launch(["-uitest-calendar-denied"])
        newEntry(app)
        showMyDay(app)
        let note = app.staticTexts["yourDayCalendarOff"]
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        XCTAssertEqual(note.label, "Calendar access is off.")
        XCTAssertTrue(app.buttons["yourDayOpenSettings"].exists)
        XCTAssertTrue(item(app, "workout-demo-run").exists)
        XCTAssertFalse(item(app, "event-demo-lunch").exists)
        XCTAssertFalse(item(app, "event-demo-dentist").exists)
    }

    /// No Health data for the day (or no Health access: Health hides it): one note with "Open Settings"; the events
    /// still show.
    @MainActor
    func testNoHealthShowsNote() {
        let app = launch(["-uitest-no-health"])
        newEntry(app)
        let show = app.buttons["yourDayShowButton"]
        XCTAssertTrue(show.waitForExistence(timeout: 10))
        show.tap()
        let note = app.staticTexts["yourDayNoHealth"]
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        XCTAssertEqual(note.label, "No Health data for this day.")
        let settings = app.buttons["yourDayHealthSettings"]
        XCTAssertTrue(settings.exists)
        XCTAssertEqual(settings.label, "Open Settings")
        XCTAssertTrue(item(app, "event-demo-lunch").exists)
        XCTAssertFalse(item(app, "sleep").exists)
        // No HRV at all: no stress tile.
        XCTAssertFalse(app.buttons["stressTile"].exists)
    }
}
