import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The widgets' data: what they show from the plain day marker (`JournalGlance`: today, the streak and its reset, the
/// 05:00 rule, the 7 dots, the timeline), the marker in the App Group (new fields, the move from the old folder, no
/// entry content), and the widgets' link into the app. Markers live in temporary folders, except where a test checks
/// the App Group path itself.
@MainActor
struct WidgetTests {
    private static func day(_ text: String) -> CalendarDay {
        guard let day = CalendarDay(text) else { preconditionFailure("not a day: \(text)") }
        return day
    }

    private static func marker(_ days: [String], streak: Int?, end: String?) -> HabitMarker.Content {
        HabitMarker.Content(days: days, lastNudgedDay: nil, streak: streak, streakEnd: end)
    }

    // MARK: Today and the streak

    @Test func todayWrittenOrNot() {
        let written = JournalGlance(
            marker: Self.marker(["2026-12-17", "2026-12-18"], streak: 2, end: "2026-12-18"),
            today: Self.day("2026-12-18"))
        #expect(written.todayWritten)
        #expect(written.todayText == "Today ✓")
        #expect(written.inlineText == "Journal: today ✓")
        #expect(written.streakText == "2 days")
        #expect(written.accessibilityText == "Today is written. Streak: 2 days.")

        let open = JournalGlance(
            marker: Self.marker(["2026-12-17"], streak: 1, end: "2026-12-18"), today: Self.day("2026-12-18"))
        #expect(!open.todayWritten)
        #expect(open.todayText == "Write today")
        #expect(open.inlineText == "Journal: write today")
        #expect(open.streakText == "1 day")

        // No marker yet (the app never ran with the widgets): nothing written, no streak.
        let empty = JournalGlance(marker: .empty, today: Self.day("2026-12-18"))
        #expect(!empty.todayWritten && empty.streak == 0)
        #expect(empty.streakText == "No streak")
        #expect(empty.accessibilityText == "Today is not written yet. No streak.")
        #expect(JournalGlance.streakText(26) == "26 days")
    }

    /// The streak reset rule: the stored streak holds on its own day and, when that day has an entry, through the next
    /// journal day (today is not over); it is 0 once a journal day with no entry has ended.
    @Test func streakShownOrReset() {
        let today = Self.day("2026-12-18")
        func shown(_ days: [String], streak: Int?, end: String?) -> Int {
            JournalGlance(marker: Self.marker(days, streak: streak, end: end), today: today).streak
        }
        // Computed today.
        #expect(shown(["2026-12-17", "2026-12-18"], streak: 5, end: "2026-12-18") == 5)
        #expect(shown(["2026-12-17"], streak: 4, end: "2026-12-18") == 4)
        // Computed yesterday, which has an entry: today is not over, the streak still shows.
        #expect(shown(["2026-12-16", "2026-12-17"], streak: 9, end: "2026-12-17") == 9)
        // Computed yesterday, which has no entry: yesterday ended empty, the streak is broken.
        #expect(shown(["2026-12-16"], streak: 8, end: "2026-12-17") == 0)
        // Computed two or more days ago: a day with no entry ended since.
        #expect(shown(["2026-12-15", "2026-12-16"], streak: 7, end: "2026-12-16") == 0)
        #expect(shown(["2026-12-01"], streak: 30, end: "2026-12-01") == 0)
        // A clock moved back: the day the app computed is after today; the stored streak shows.
        #expect(shown(["2026-12-19"], streak: 3, end: "2026-12-19") == 3)
        // No streak stored (a marker from before the widgets), or a broken day.
        #expect(shown(["2026-12-17", "2026-12-18"], streak: nil, end: nil) == 0)
        #expect(shown(["2026-12-18"], streak: 2, end: "x") == 0)
        #expect(shown(["2026-12-18"], streak: -1, end: "2026-12-18") == 0)
    }

    /// Before 05:00 the journal day is still the day before: "Today" and the streak roll over at 05:00, not midnight.
    @Test func fiveAMRule() {
        let marker = Self.marker(["2026-12-16", "2026-12-17", "2026-12-18"], streak: 3, end: "2026-12-18")
        let late = JournalGlance(marker: marker, at: RemindersTests.at("2026-12-19 04:59"))
        #expect(late.today == Self.day("2026-12-18"))
        #expect(late.todayWritten && late.streak == 3)
        let morning = JournalGlance(marker: marker, at: RemindersTests.at("2026-12-19 05:00"))
        #expect(morning.today == Self.day("2026-12-19"))
        #expect(!morning.todayWritten && morning.streak == 3)
        // The next morning, 19 December ended with no entry.
        let nextMorning = JournalGlance(marker: marker, at: RemindersTests.at("2026-12-20 05:00"))
        #expect(nextMorning.streak == 0)
        #expect(JournalGlance(marker: marker, at: RemindersTests.at("2026-12-20 04:59")).streak == 3)
        // The app and the widgets use the same clock.
        for time in ["2026-12-19 04:59", "2026-12-19 05:00", "2026-12-19 00:00", "2026-12-18 23:59"] {
            let date = RemindersTests.at(time)
            #expect(JournalClock.journalDay(for: date).text == EntryDay.journalDay(for: date))
        }
    }

    @Test func sevenDots() {
        let glance = JournalGlance(
            marker: Self.marker(["2026-12-12", "2026-12-14", "2026-12-17", "2026-12-18"], streak: 2, end: "2026-12-18"),
            today: Self.day("2026-12-18"))
        #expect(glance.dots.map(\.day.text) == [
            "2026-12-12", "2026-12-13", "2026-12-14", "2026-12-15", "2026-12-16", "2026-12-17", "2026-12-18",
        ])
        #expect(glance.dots.map(\.written) == [true, false, true, false, false, true, true])
        #expect(glance.dots.map(\.isToday) == [false, false, false, false, false, false, true])
        // Days after the marker's day are not written (the app writes the marker after every change).
        let later = JournalGlance(
            marker: Self.marker(["2026-12-17", "2026-12-18"], streak: 2, end: "2026-12-18"),
            today: Self.day("2026-12-20"))
        #expect(later.dots.map(\.written) == [false, false, false, true, true, false, false])
        // Weekday initials in the iPhone's language: 18 December 2026 is a Friday.
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US")
        #expect(glance.dots.map { JournalGlance.initial(of: $0.day, calendar: calendar) } == [
            "S", "S", "M", "T", "W", "T", "F",
        ])
        calendar.locale = Locale(identifier: "pt_BR")
        #expect(JournalGlance.initial(of: Self.day("2026-12-14"), calendar: calendar) == "S")
        #expect(JournalGlance.initial(of: Self.day("2026-12-16"), calendar: calendar) == "Q")
    }

    /// Timeline entries now, at the next midnight and at the next 05:00, in time order.
    @Test func timelineRollsOverWithoutTheApp() {
        let marker = Self.marker(["2026-12-17", "2026-12-18"], streak: 2, end: "2026-12-18")
        let evening = JournalGlance.timeline(marker: marker, now: RemindersTests.at("2026-12-18 21:30"))
        #expect(evening.map(\.date) == [
            RemindersTests.at("2026-12-18 21:30"), RemindersTests.at("2026-12-19 00:00"),
            RemindersTests.at("2026-12-19 05:00"),
        ])
        #expect(evening.map(\.glance.todayWritten) == [true, true, false])
        #expect(evening.map(\.glance.today.text) == ["2026-12-18", "2026-12-18", "2026-12-19"])
        #expect(evening.map(\.glance.streak) == [2, 2, 2])

        let night = JournalGlance.timeline(marker: marker, now: RemindersTests.at("2026-12-19 01:15"))
        #expect(night.map(\.date) == [
            RemindersTests.at("2026-12-19 01:15"), RemindersTests.at("2026-12-19 05:00"),
            RemindersTests.at("2026-12-20 00:00"),
        ])

        // A night when the clock skips midnight (Chile's summer time starts at 24:00): the day still starts once.
        let zone = TimeZone(identifier: "America/Santiago")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let beforeChange = calendar.date(from: DateComponents(year: 2026, month: 9, day: 5, hour: 22))!
        let dates = JournalClock.rollovers(after: beforeChange, timeZone: zone)
        #expect(dates.count == 2)
        #expect(dates.first == calendar.startOfDay(for: dates[1]))
        #expect(dates.map { calendar.component(.day, from: $0) } == [6, 6])
        #expect(calendar.component(.hour, from: dates[1]) == 5)
    }

    // MARK: The link

    @Test func todayLink() {
        #expect(JournalLink.today.absoluteString == "openjournal://today")
        for text in ["openjournal://today", "OpenJournal://TODAY", "openjournal://today/"] {
            #expect(JournalLink.isToday(URL(string: text)!), "\(text)")
        }
        for text in [
            "openjournal://day", "https://today", "openjournal://today/2026-12-18", "openjournal://today?day=x",
            "openjournal://today#x", "openjournal:today",
        ] {
            #expect(!JournalLink.isToday(URL(string: text)!), "\(text)")
        }
    }

    /// A tap on a widget opens today's journal day: after the unlock when the journal is locked (a new entry), at once
    /// when it is open (its entry). Other links open nothing.
    @Test func todayLinkOpensToday() async throws {
        let rig = try WidgetRig()
        defer { rig.cleanUp() }
        // 01:30 on 19 December: the journal day is still the 18th.
        let model = rig.model(currentDate: { RemindersTests.at("2026-12-19 01:30") })
        #expect(model.screen == .locked)
        model.open(url: JournalLink.today)
        #expect(model.habitRoute == nil)
        await model.unlock()
        #expect(model.habitRoute == .newEntry(day: "2026-12-18"))
        model.clearRoute()

        // Today has an entry now: the link opens it.
        let saved = try await #require(model.repository).save(rig.entry("2026-12-18", "Text."), original: nil)
        model.open(url: JournalLink.today)
        #expect(model.habitRoute == .entry(saved.id))
        model.clearRoute()

        for text in ["openjournal://day", "https://example.test/today", "openjournal://today/x"] {
            model.open(url: URL(string: text)!)
            #expect(model.habitRoute == nil)
        }
    }

    /// A widget link or a reminder tap that brings the app back from the background arrives before `.active`, while
    /// the journal still looks open. Nothing is routed under the privacy cover: the day waits for the lock decision at
    /// `.active`, then opens at once (back before `lockAfter`) or after Face ID (the journal locked).
    @Test func linkWaitsForTheLockDecision() async throws {
        let rig = try WidgetRig()
        defer { rig.cleanUp() }
        let model = rig.model(currentDate: { RemindersTests.at("2026-12-18 20:00") })
        model.scenePhase(.active)
        await model.unlock()
        #expect(model.screen == .journal)

        // Away longer than `lockAfter` (60 s): the link comes in the background, the journal locks at `.active`, and
        // today opens after Face ID.
        model.scenePhase(.inactive)
        model.scenePhase(.background)
        rig.clock.advance(120)
        model.open(url: JournalLink.today)
        #expect(model.habitRoute == nil)
        model.scenePhase(.inactive)
        #expect(model.habitRoute == nil)
        model.scenePhase(.active)
        #expect(model.screen == .locked)
        #expect(model.habitRoute == nil)
        await model.unlock()
        #expect(model.habitRoute == .newEntry(day: "2026-12-18"))
        model.clearRoute()

        // Away for a short time: the journal stays open, and today opens at `.active`.
        model.scenePhase(.background)
        rig.clock.advance(5)
        model.open(url: JournalLink.today)
        #expect(model.habitRoute == nil)
        model.scenePhase(.active)
        #expect(model.screen == .journal)
        #expect(model.habitRoute == .newEntry(day: "2026-12-18"))
        model.clearRoute()

        // A reminder tap takes the same way.
        let router = NotificationRouter()
        router.model = model
        model.scenePhase(.background)
        rig.clock.advance(120)
        router.handle(userInfo: ["day": "2026-12-17"])
        #expect(model.habitRoute == nil)
        model.scenePhase(.active)
        #expect(model.screen == .locked && model.habitRoute == nil)
        await model.unlock()
        #expect(model.habitRoute == .newEntry(day: "2026-12-17"))
    }

    /// A link that comes while an editor is open opens nothing, also later: no second new entry after the save.
    @Test func linkIgnoredWhileEditing() async throws {
        let rig = try WidgetRig()
        defer { rig.cleanUp() }
        let model = rig.model(currentDate: { RemindersTests.at("2026-12-18 20:00") })
        model.scenePhase(.active)
        await model.unlock()
        let draft = try #require(model.openEditor(entry: nil))
        model.open(url: JournalLink.today)
        #expect(model.habitRoute == nil)
        // The same from the background (the editor stays open, back before `lockAfter`).
        model.scenePhase(.background)
        rig.clock.advance(5)
        model.open(url: JournalLink.today)
        model.scenePhase(.active)
        #expect(model.habitRoute == nil)
        model.editorClosed(draft)
        #expect(model.habitRoute == nil)

        // With the editor closed, the link opens today again.
        model.open(url: JournalLink.today)
        #expect(model.habitRoute == .newEntry(day: "2026-12-18"))
    }

    // MARK: The marker

    @Test func markerStoresTheStreak() throws {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        #expect(try marker.update(daysWithEntries: ["2026-12-17", "2026-12-18"], today: "2026-12-18", streak: 4))
        #expect(marker.read() == Self.marker(["2026-12-17", "2026-12-18"], streak: 4, end: "2026-12-18"))
        #expect(
            try String(contentsOf: marker.fileURL, encoding: .utf8)
                == #"{"days":["2026-12-17","2026-12-18"],"streak":4,"streakEnd":"2026-12-18"}"#)
        // The same values again: nothing written.
        #expect(try !marker.update(daysWithEntries: ["2026-12-17", "2026-12-18"], today: "2026-12-18", streak: 4))
        // An update without a streak (none computed) and a reminder keep it.
        try marker.update(daysWithEntries: ["2026-12-18"], today: "2026-12-18")
        try marker.setLastNudged("2026-12-18")
        #expect(marker.read().streak == 4 && marker.read().streakEnd == "2026-12-18")
        // A new journal day moves `streakEnd`.
        #expect(try marker.update(daysWithEntries: ["2026-12-18"], today: "2026-12-19", streak: 1))
        #expect(marker.read().streakEnd == "2026-12-19")

        // A marker from before the widgets reads as before: no streak.
        try Data(#"{"days":["2026-12-18"],"lastNudgedDay":"2026-12-17"}"#.utf8).write(to: marker.fileURL)
        #expect(marker.read() == HabitMarker.Content(days: ["2026-12-18"], lastNudgedDay: "2026-12-17"))
        #expect(marker.read().streak == nil)
    }

    @Test func markerForTheWidgets() throws {
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        // Missing: nothing known yet.
        #expect(marker.readIfAvailable() == .empty)
        try marker.update(daysWithEntries: ["2026-12-18"], today: "2026-12-18", streak: 1)
        #expect(marker.readIfAvailable() == marker.read())
        // Broken: no facts at all (the widget shows a redacted sample), unlike the bedtime check's empty read.
        try Data("not json".utf8).write(to: marker.fileURL)
        #expect(marker.readIfAvailable() == nil)
        #expect(marker.read() == .empty)
    }

    /// The app's marker is in the App Group container that the widget extension shares.
    @Test func markerLivesInTheAppGroup() throws {
        let bundleID = try #require(Bundle.main.bundleIdentifier)
        #expect(HabitMarker.appGroupID == "group.\(bundleID)")
        let shared = try #require(HabitMarker.sharedDirectory)
        let container = try #require(
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.\(bundleID)"))
        #expect(shared.standardizedFileURL.path.hasPrefix(container.standardizedFileURL.path))
        #expect(shared.lastPathComponent == "OpenJournal-reminders")
        #expect(HabitMarker.defaultDirectory == shared)
        #expect(HabitMarker().directory == shared)
        #expect(HabitMarker.shared()?.directory == shared)
        #expect(HabitMarker.legacyDirectory != shared)
    }

    /// The old marker (the app's own Application Support) moves to the App Group once, with its protection and backup
    /// rules; a marker already there wins; a broken old one goes.
    @Test func markerMovesOnce() throws {
        let old = HabitMarker.temporary()
        let new = HabitMarker.temporary()
        defer {
            old.cleanUp()
            new.cleanUp()
        }
        try old.update(daysWithEntries: ["2026-12-17", "2026-12-18"], today: "2026-12-18")
        try old.setLastNudged("2026-12-16")
        let before = old.read()

        new.migrate(from: old.directory)
        #expect(new.read() == before)
        #expect(!FileManager.default.fileExists(atPath: old.fileURL.path))
        #expect(!FileManager.default.fileExists(atPath: old.directory.path))
        let values = try URL(fileURLWithPath: new.fileURL.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        let attributes = try FileManager.default.attributesOfItem(atPath: new.fileURL.path)
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            #expect(protection == .completeUntilFirstUserAuthentication)
        }
        // Again: nothing to move, nothing changes.
        new.migrate(from: old.directory)
        #expect(new.read() == before)
        // From the same folder: nothing happens.
        new.migrate(from: new.directory)
        #expect(new.read() == before)

        // A marker already in the new folder wins; the old one goes.
        try old.update(daysWithEntries: ["2026-12-01"], today: "2026-12-01")
        new.migrate(from: old.directory)
        #expect(new.read() == before)
        #expect(!FileManager.default.fileExists(atPath: old.fileURL.path))

        // A broken old marker goes and writes nothing.
        new.cleanUp()
        try FileManager.default.createDirectory(at: old.directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: old.fileURL)
        new.migrate(from: old.directory)
        #expect(!FileManager.default.fileExists(atPath: old.fileURL.path))
        #expect(!FileManager.default.fileExists(atPath: new.fileURL.path))
    }

    /// The old file could not be read at the first launch (before the first unlock), and the app wrote a new marker
    /// since: the next move keeps the new days and streak and the later reminded day of the two.
    @Test func markerMoveKeepsTheLaterRemindedDay() throws {
        let old = HabitMarker.temporary()
        let new = HabitMarker.temporary()
        defer {
            old.cleanUp()
            new.cleanUp()
        }
        try old.update(daysWithEntries: ["2026-12-16"], today: "2026-12-16")
        try old.setLastNudged("2026-12-17")
        try new.update(daysWithEntries: ["2026-12-18"], today: "2026-12-18", streak: 1)

        new.migrate(from: old.directory)
        #expect(
            new.read()
                == HabitMarker.Content(
                    days: ["2026-12-18"], lastNudgedDay: "2026-12-17", streak: 1, streakEnd: "2026-12-18"))
        #expect(!FileManager.default.fileExists(atPath: old.fileURL.path))

        // An older reminded day never replaces a later one.
        try old.setLastNudged("2026-12-10")
        new.migrate(from: old.directory)
        #expect(new.read().lastNudgedDay == "2026-12-17")
        #expect(!FileManager.default.fileExists(atPath: old.fileURL.path))
    }

    /// A move that cannot write the new marker keeps the old file for the next launch.
    @Test func markerMoveThatCannotWriteKeepsTheOldFile() throws {
        let old = HabitMarker.temporary()
        let new = HabitMarker.temporary()
        defer {
            old.cleanUp()
            new.cleanUp()
        }
        try old.update(daysWithEntries: ["2026-12-18"], today: "2026-12-18")
        try old.setLastNudged("2026-12-17")
        let before = old.read()
        // A plain file where the new folder must go: the folder cannot be made.
        try Data("not a folder".utf8).write(to: new.directory)

        new.migrate(from: old.directory)
        #expect(old.read() == before)
        #expect(FileManager.default.fileExists(atPath: old.fileURL.path))

        // The next launch, with a folder that can be made, moves it.
        try FileManager.default.removeItem(at: new.directory)
        new.migrate(from: old.directory)
        #expect(new.read() == before)
        #expect(!FileManager.default.fileExists(atPath: old.fileURL.path))
    }

    /// The privacy rule: after the app wrote it, the marker holds journal days, the reminded day and the streak only:
    /// no text, title, place, time zone or id of an entry.
    @Test func markerHoldsNoEntryContent() async throws {
        let rig = try WidgetRig()
        defer { rig.cleanUp() }
        let model = rig.model(currentDate: { RemindersTests.at("2026-12-18 20:00") })
        await model.unlock()
        let repository = try #require(model.repository)
        var secret = rig.entry("2026-12-18", "Secret body words.")
        secret.title = "Secret title"
        secret.places = [
            Place(name: "Secret Place", address: "1 Hidden Road", latitude: 1, longitude: 2, source: .search)
        ]
        let saved = try await repository.save(secret, original: nil)
        _ = try await repository.save(rig.entry("2026-12-17", "Other secret."), original: nil)
        #expect(await rig.eventually { rig.marker.read().days == ["2026-12-17", "2026-12-18"] })

        let text = try String(contentsOf: rig.marker.fileURL, encoding: .utf8)
        for word in [
            "Secret", "secret", "Hidden", saved.id.uuidString, saved.id.uuidString.lowercased(), saved.timeZone, "body",
            "title", "places",
        ] {
            #expect(!text.contains(word), "\(word)")
        }
        let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(Set(object.keys).isSubset(of: ["days", "lastNudgedDay", "streak", "streakEnd"]))
        #expect(rig.marker.read() == Self.marker(["2026-12-17", "2026-12-18"], streak: 2, end: "2026-12-18"))
    }

    /// The app keeps the marker's streak up to date and reloads the widgets when it changed, and at each unlock.
    @Test func appUpdatesTheStreakAndReloadsWidgets() async throws {
        let rig = try WidgetRig()
        defer { rig.cleanUp() }
        let model = rig.model(currentDate: { RemindersTests.at("2026-12-18 20:00") })
        await model.unlock()
        // The unlock: the marker is written (no entries: no streak) and the widgets reload.
        #expect(rig.marker.read() == Self.marker([], streak: 0, end: "2026-12-18"))
        #expect(rig.reloads.value == 1)

        let repository = try #require(model.repository)
        _ = try await repository.save(rig.entry("2026-12-17", "Yesterday."), original: nil)
        #expect(await rig.eventually { rig.marker.read().streak == 1 })
        #expect(await rig.eventually { rig.reloads.value == 2 })
        let today = try await repository.save(rig.entry("2026-12-18", "Today."), original: nil)
        #expect(await rig.eventually { rig.marker.read().streak == 2 })
        #expect(await rig.eventually { rig.reloads.value == 3 })

        // An edit that changes no day and no streak: the marker stays, no reload.
        var edited = today
        edited.body = "Today, longer."
        _ = try await repository.save(edited, original: today)
        await rig.settle(model)
        #expect(rig.reloads.value == 3)

        // The lock keeps the marker; the next unlock reloads the widgets again.
        model.lockNow()
        #expect(rig.marker.read().streak == 2)
        await model.unlock()
        await rig.settle(model)
        #expect(rig.reloads.value == 4)
    }
}

/// A set-up app on an in-memory server with fake notifications, a temporary marker and a widget reload counter.
@MainActor
private struct WidgetRig {
    final class Counter {
        var value = 0
    }

    /// The lock's clock: a test moves it to pass `lockAfter` in the background.
    final class Clock: @unchecked Sendable {
        var instant = ContinuousClock.now
        func advance(_ seconds: Int) { instant = instant.advanced(by: .seconds(seconds)) }
    }

    let vault = MemoryVault()
    let api = InMemoryJournalAPI()
    let defaults: UserDefaults
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("WidgetTests-\(UUID().uuidString)", isDirectory: true)
    let marker = HabitMarker.temporary()
    let reloads = Counter()
    let clock = Clock()

    init() throws {
        guard let defaults = UserDefaults(suiteName: "WidgetTests-\(UUID().uuidString)") else {
            preconditionFailure("no defaults")
        }
        self.defaults = defaults
        var config = AppConfig(defaults: defaults)
        config.serverURL = URL(string: "https://journal.example.test")
        config.immichURL = URL(string: "https://immich.example.test")
        try vault.storeJournalKey(.generate())
        try vault.store("token", for: .deviceToken)
        try vault.store("immich", for: .immichAPIKey)
    }

    func model(currentDate: @escaping () -> Date) -> AppModel {
        let api = api
        let reloads = reloads
        let clock = clock
        return AppModel(
            vault: vault, config: AppConfig(defaults: defaults), storeDirectory: directory,
            makeAPI: { _, _ in api }, makeKeyringServer: { _, _ in api }, now: { clock.instant },
            biometryLockedOut: { false },
            currentDate: currentDate, notificationCenter: NotificationCenter(), notifications: FakeNotifications(),
            marker: marker, reloadWidgets: { reloads.value += 1 }, moodInferrer: nil)
    }

    func entry(_ day: String, _ body: String) -> Entry {
        let written = RemindersTests.at("\(day) 21:00")
        return Entry(
            id: UUID(), day: day, timeZone: TimeZone.current.identifier, createdAt: written, updatedAt: written,
            body: body)
    }

    /// Waits until `condition` holds: the marker follows a change of the entries in a task.
    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }

    /// Lets the tasks that a change of the entries starts run.
    func settle(_ model: AppModel) async {
        await model.syncTask?.value
        for _ in 0..<20 { await Task.yield() }
        await model.reminderTask?.value
    }

    func cleanUp() {
        marker.cleanUp()
        try? FileManager.default.removeItem(at: directory)
    }
}
