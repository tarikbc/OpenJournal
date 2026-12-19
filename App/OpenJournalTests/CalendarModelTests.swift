import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The calendar and the streaks in the app: journal days (never creation times), the 5 a.m. rule on the app's one
/// clock, new entries on a chosen day, routes for a tapped day, moves, the habit start setting, and days opened while
/// the journal is locked.
@MainActor
struct CalendarModelTests {
    /// A wall clock that a test can move.
    private final class TestClock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func d(_ text: String) -> CalendarDay {
        guard let day = CalendarDay(text) else { preconditionFailure("not a day: \(text)") }
        return day
    }

    /// `day` at `hour`:`minute` on this iPhone's clock (its time zone).
    private static func local(_ day: String, _ hour: Int, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
            let date = calendar.date(
                from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: hour, minute: minute))
        else { preconditionFailure(day) }
        return date
    }

    private static func defaults() -> UserDefaults {
        guard let defaults = UserDefaults(suiteName: "CalendarModelTests-\(UUID().uuidString)") else {
            preconditionFailure("no defaults")
        }
        return defaults
    }

    private func entry(_ day: String, title: String = "An entry", createdAt: Date? = nil) -> Entry {
        let written = createdAt ?? Self.local(day, 21)
        return Entry(
            id: UUID(), day: day, timeZone: TimeZone.current.identifier, createdAt: written, updatedAt: written,
            title: title, body: "Text.")
    }

    /// A repository holding entries on `days` (one entry per string).
    private func journal(_ days: [String]) async throws -> (TestJournal, [Entry]) {
        let journal = try TestJournal()
        try await journal.repository.load()
        var saved: [Entry] = []
        for day in days {
            saved.append(try await journal.repository.save(entry(day), original: nil))
        }
        return (journal, saved)
    }

    // MARK: Journal days

    @Test func calendarUsesEntryDayNotCreationTime() async throws {
        let (journal, _) = try await self.journal([])
        defer { journal.cleanUp() }
        // Written on the 20th about the 17th (a day filled in later).
        _ = try await journal.repository.save(
            entry("2026-12-17", createdAt: Self.local("2026-12-20", 10)), original: nil)
        let model = CalendarModel(
            repository: journal.repository, config: AppConfig(defaults: Self.defaults()),
            now: { Self.local("2026-12-20", 12) })
        let stats = model.stats
        #expect(stats.counts[d("2026-12-17")] == 1)
        #expect(stats.counts[d("2026-12-20")] == nil)
        #expect(stats.state(of: d("2026-12-17")) == .filled(count: 1))
        #expect(stats.state(of: d("2026-12-20")) == .open)
        #expect(model.entries(on: d("2026-12-17")).count == 1 && model.entries(on: d("2026-12-20")).isEmpty)
        #expect(stats.daysToFill.map(\.text) == ["2026-12-19", "2026-12-18"])
    }

    @Test func afterMidnightCountsForDayBefore() async throws {
        let (journal, _) = try await self.journal(["2026-12-16"])
        defer { journal.cleanUp() }
        let clock = TestClock(Self.local("2026-12-18", 0, 40))
        // The editor opened at 00:40 writes about the 17th.
        let draft = EditorDraft(repository: journal.repository, entry: nil, now: clock.now)
        draft.title = "Late night"
        try await draft.save()
        let saved = try #require(journal.repository.entries.first { $0.title == "Late night" })
        #expect(saved.day == "2026-12-17")

        let model = CalendarModel(
            repository: journal.repository, config: AppConfig(defaults: Self.defaults()), now: { clock.now })
        var stats = model.stats
        #expect(stats.today == d("2026-12-17"))
        #expect(stats.currentStreak == 2)
        #expect(stats.state(of: d("2026-12-17")) == .filled(count: 1))
        #expect(stats.state(of: d("2026-12-18")) == .future)
        #expect(stats.daysToFill.isEmpty)
        #expect(model.route(for: d("2026-12-18")) == nil)

        // At 05:00 the 18th starts: the streak holds while the 18th is still open.
        clock.now = Self.local("2026-12-18", 5)
        model.refreshToday()
        stats = model.stats
        #expect(stats.today == d("2026-12-18") && stats.currentStreak == 2)
        #expect(stats.state(of: d("2026-12-18")) == .open && stats.daysToFill.isEmpty)
    }

    /// The app's clock (`AppModel.currentDate`) drives every journal day the screens use: today, the new entry's
    /// day, Today's photos and the calendar.
    @Test func appClockAfterMidnightUsesDayBefore() async throws {
        let rig = try AppRig()
        let model = rig.model(currentDate: { Self.local("2026-12-18", 0, 40) })
        #expect(model.journalDay() == "2026-12-17")
        await model.unlock()
        let calendar = try #require(model.calendar)
        #expect(calendar.today == d("2026-12-17"))
        let photos = model.makeTodayPhotosModel(day: model.journalDay(), purpose: .newEntry)
        #expect(photos.today == "2026-12-17" && photos.day == "2026-12-17" && photos.lastDay == "2026-12-17")
        let draft = try #require(model.openEditor(entry: nil))
        #expect(draft.latestDay == "2026-12-17")
        // The new entry's title is its journal day's (in the iPhone's language).
        #expect(draft.title == EntryDay.defaultTitle(for: "2026-12-17"))
        draft.title = "After midnight"
        try await draft.save()
        let saved = try #require(model.repository?.entries.first)
        #expect(saved.day == "2026-12-17" && saved.createdAt == Self.local("2026-12-18", 0, 40))
        #expect(calendar.stats.state(of: d("2026-12-17")) == .filled(count: 1))
        #expect(calendar.stats.currentStreak == 1)
    }

    @Test func newEntryOnChosenDay() async throws {
        let (journal, _) = try await self.journal(["2026-12-09", "2026-12-11"])
        defer { journal.cleanUp() }
        let now = Self.local("2026-12-18", 21)
        let model = CalendarModel(
            repository: journal.repository, config: AppConfig(defaults: Self.defaults()), now: { now })
        #expect(model.stats.daysToFill.contains(d("2026-12-10")))
        #expect(model.route(for: d("2026-12-10")) == .newEntry(day: "2026-12-10"))

        let draft = EditorDraft(repository: journal.repository, entry: nil, now: now, day: "2026-12-10")
        draft.title = "The day I forgot"
        try await draft.save()
        let saved = try #require(journal.repository.entries.first { $0.title == "The day I forgot" })
        #expect(saved.day == "2026-12-10")
        #expect(saved.createdAt == now)
        #expect(model.stats.counts[d("2026-12-10")] == 1)
        #expect(!model.stats.daysToFill.contains(d("2026-12-10")))
        #expect(model.route(for: d("2026-12-10")) == .entry(saved.id))
    }

    @Test func routeForDay() {
        let one = entry("2026-12-15")
        let twoA = entry("2026-12-16")
        let twoB = entry("2026-12-16")
        let future = entry("2026-12-20")
        let entries = [future, twoA, twoB, one]
        func route(_ day: String) -> JournalRoute? {
            CalendarModel.route(for: day, entries: entries, today: "2026-12-18")
        }
        #expect(route("2026-12-14") == .newEntry(day: "2026-12-14"))
        #expect(route("2026-12-15") == .entry(one.id))
        #expect(route("2026-12-16") == .day("2026-12-16"))
        #expect(route("2026-12-19") == nil)
        #expect(route("2026-12-18") == .newEntry(day: "2026-12-18"))
        // A future day with an entry opens it; a string that is not a day opens nothing.
        #expect(route("2026-12-20") == .entry(future.id))
        #expect(route("2026-02-31") == nil && route("") == nil && route("2026-12-1") == nil)
        #expect(JournalRoute.newEntry(day: "2026-12-14").id != JournalRoute.day("2026-12-14").id)
    }

    // MARK: Moves

    @Test func moveEntryToEmptyNeighbour() async throws {
        let (journal, saved) = try await self.journal(["2026-12-10", "2026-12-12", "2026-12-12", "2026-12-14"])
        defer { journal.cleanUp() }
        let repository = journal.repository
        let model = CalendarModel(
            repository: repository, config: AppConfig(defaults: Self.defaults()),
            now: { Self.local("2026-12-15", 20) })
        #expect(model.stats.crowdedDays == [d("2026-12-12")])
        #expect(model.stats.emptyNeighbours(of: d("2026-12-12")) == [d("2026-12-11"), d("2026-12-13")])
        let (kept, moving) = (saved[1], saved[2])

        let moved = try await model.move(moving, to: d("2026-12-11"))
        #expect(moved.id == moving.id && moved.day == "2026-12-11" && moved.conflictOf == nil)
        #expect(moved.title == moving.title && moved.body == moving.body && moved.createdAt == moving.createdAt)
        #expect(model.entries(on: d("2026-12-12")).map(\.id) == [kept.id])
        #expect(model.entries(on: d("2026-12-11")).map(\.id) == [moving.id])
        #expect(repository.entries.count == 4 && repository.entries.allSatisfy { $0.conflictOf == nil })
        #expect(model.stats.crowdedDays.isEmpty)
        #expect(model.stats.daysToFill.map(\.text) == ["2026-12-13"])
        #expect(repository.unsyncedIDs.contains(moving.id))
        // The move is stored: the next unlock reads it.
        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries.first { $0.id == moving.id }?.day == "2026-12-11")

        // An entry that changed since it was shown (another device's edit) is not moved, and no copy is made.
        var edited = kept
        edited.body = "Changed on another device."
        let stored = try await repository.save(edited, original: kept)
        await #expect(throws: JournalRepositoryError.changedSinceShown) {
            try await model.move(kept, to: d("2026-12-13"))
        }
        #expect(repository.entries.count == 4 && repository.entries.allSatisfy { $0.conflictOf == nil })
        #expect(model.entries(on: d("2026-12-12")).map(\.id) == [stored.id])
        // Never to a day after today.
        await #expect(throws: CalendarModel.MoveError.futureDay) {
            try await model.move(stored, to: d("2026-12-16"))
        }
        #expect(model.entries(on: d("2026-12-16")).isEmpty)
    }

    /// A conflict copy is a second version of an entry, not an entry put on the wrong day: it never makes its day
    /// crowded and never offers a move.
    @Test func conflictCopyIsNotCrowded() async throws {
        let (journal, saved) = try await self.journal(["2026-12-10", "2026-12-12", "2026-12-14"])
        defer { journal.cleanUp() }
        let repository = journal.repository
        let original = saved[1]
        var copy = entry("2026-12-12")
        copy.conflictOf = original.id
        let storedCopy = try await repository.save(copy, original: nil)
        let model = CalendarModel(
            repository: repository, config: AppConfig(defaults: Self.defaults()),
            now: { Self.local("2026-12-15", 20) })

        // The entry and its copy, next to the empty 11th and 13th: two entries on the day, not crowded.
        let stats = model.stats
        #expect(stats.state(of: d("2026-12-12")) == .filled(count: 2))
        #expect(stats.crowdedDays.isEmpty)
        #expect(stats.daysToFill.map(\.text) == ["2026-12-13", "2026-12-11"])
        #expect(CalendarModel.moveTargets(for: original, stats: stats).isEmpty)
        #expect(CalendarModel.moveTargets(for: storedCopy, stats: stats).isEmpty)

        // Two entries and a copy: crowded; only the entries offer a move.
        let other = try await repository.save(entry("2026-12-12"), original: nil)
        let crowded = model.stats
        #expect(crowded.crowdedDays == [d("2026-12-12")])
        #expect(CalendarModel.moveTargets(for: other, stats: crowded) == [d("2026-12-11"), d("2026-12-13")])
        #expect(CalendarModel.moveTargets(for: original, stats: crowded) == [d("2026-12-11"), d("2026-12-13")])
        #expect(CalendarModel.moveTargets(for: storedCopy, stats: crowded).isEmpty)
        // An entry of a day that is not crowded offers no move.
        #expect(CalendarModel.moveTargets(for: saved[0], stats: crowded).isEmpty)
    }

    /// The tests pin the language: the iPhone's own language gives other names.
    private static let british = Locale(identifier: "en_GB")

    @Test func moveUpdatesDefaultTitle() async throws {
        let (journal, _) = try await self.journal([])
        defer { journal.cleanUp() }
        let repository = journal.repository
        let model = CalendarModel(
            repository: repository, config: AppConfig(defaults: Self.defaults()),
            now: { Self.local("2026-12-15", 20) }, locale: Self.british)

        // A title that is still its day's default (spaces around it too) becomes the new day's.
        let titled = try await repository.save(entry("2026-12-12", title: "Saturday, 12 Dec 2026"), original: nil)
        let moved = try await model.move(titled, to: d("2026-12-11"))
        #expect(moved.day == "2026-12-11" && moved.title == "Friday, 11 Dec 2026" && moved.body == titled.body)
        #expect(repository.entries.first { $0.id == titled.id }?.title == "Friday, 11 Dec 2026")
        let spaced = try await repository.save(entry("2026-12-12", title: " Saturday, 12 Dec 2026  "), original: nil)
        #expect(try await model.move(spaced, to: d("2026-12-13")).title == "Sunday, 13 Dec 2026")

        // An entry with no title stays without one: only a new entry gets a title.
        let plain = try await repository.save(
            Entry(
                id: UUID(), day: "2026-12-12", timeZone: TimeZone.current.identifier,
                createdAt: Self.local("2026-12-12", 21), updatedAt: Self.local("2026-12-12", 21), body: "Text."),
            original: nil)
        #expect(try await model.move(plain, to: d("2026-12-10")).title == nil)
        // The move is stored: the next unlock reads the new title.
        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries.first { $0.id == titled.id }?.title == "Friday, 11 Dec 2026")
    }

    @Test func moveKeepsTypedTitle() async throws {
        let (journal, _) = try await self.journal([])
        defer { journal.cleanUp() }
        let repository = journal.repository
        let model = CalendarModel(
            repository: repository, config: AppConfig(defaults: Self.defaults()),
            now: { Self.local("2026-12-15", 20) }, locale: Self.british)

        let typed = try await repository.save(entry("2026-12-12", title: "Market day"), original: nil)
        #expect(try await model.move(typed, to: d("2026-12-11")).title == "Market day")
        // The default title of another day is a typed title here.
        let otherDay = try await repository.save(entry("2026-12-12", title: "Thursday, 10 Dec 2026"), original: nil)
        #expect(try await model.move(otherDay, to: d("2026-12-13")).title == "Thursday, 10 Dec 2026")
        #expect(repository.entries.first { $0.id == typed.id }?.title == "Market day")
    }

    // MARK: Months and the habit start

    @Test func habitStartSetting() async throws {
        let (journal, _) = try await self.journal(["2026-12-08", "2026-12-09", "2026-12-10", "2026-12-11"])
        defer { journal.cleanUp() }
        let defaults = Self.defaults()
        let now = Self.local("2026-12-12", 20)
        let model = CalendarModel(repository: journal.repository, config: AppConfig(defaults: defaults), now: { now })
        #expect(model.habitStart == nil && model.stats.start == d("2026-12-08"))

        model.habitStart = "2026-12-05"
        #expect(model.stats.start == d("2026-12-05"))
        #expect(AppConfig(defaults: defaults).habitStart == "2026-12-05")
        #expect(model.stats.daysToFill.map(\.text) == ["2026-12-07", "2026-12-06", "2026-12-05"])
        #expect(model.stats.automaticStart == d("2026-12-08"))
        // The next unlock's model reads it back.
        let next = CalendarModel(repository: journal.repository, config: AppConfig(defaults: defaults), now: { now })
        #expect(next.habitStart == "2026-12-05" && next.stats.start == d("2026-12-05"))

        model.habitStart = nil
        #expect(model.stats.start == d("2026-12-08") && AppConfig(defaults: defaults).habitStart == nil)
        // A value that is not a day is not kept; a bad stored value reads as automatic.
        model.habitStart = "2026-02-31"
        #expect(model.habitStart == nil && AppConfig(defaults: defaults).habitStart == nil)
        defaults.set("junk", forKey: "oj.habitStart")
        #expect(AppConfig(defaults: defaults).habitStart == nil)
    }

    @Test func monthsRunFromTheEarliestStartOrEntryThroughToday() async throws {
        let empty = try TestJournal()
        defer { empty.cleanUp() }
        try await empty.repository.load()
        let now = Self.local("2026-12-18", 21)
        let none = CalendarModel(
            repository: empty.repository, config: AppConfig(defaults: Self.defaults()), now: { now },
            firstWeekday: 2)
        #expect(none.months.map(\.id) == ["2026-12"])
        // Monday first: 1 December 2026 is a Tuesday.
        #expect(none.months[0].cells.prefix(2) == [nil, d("2026-12-01")])

        let (journal, _) = try await self.journal(["2026-09-15", "2026-11-02", "2026-11-03", "2027-01-05"])
        defer { journal.cleanUp() }
        let model = CalendarModel(
            repository: journal.repository, config: AppConfig(defaults: Self.defaults()), now: { now },
            firstWeekday: 1)
        // The automatic start (2 November) is later than the first entry: the months start with the entry's month.
        // A future entry does not add months.
        #expect(model.months.map(\.id) == ["2026-09", "2026-10", "2026-11", "2026-12"])
        model.habitStart = "2026-08-20"
        #expect(model.months.first?.id == "2026-08")
        model.habitStart = "2026-12-01"
        #expect(model.months.first?.id == "2026-09")
    }

    @Test func calendarCopyUsesTheTimelineFormats() {
        let us = Locale(identifier: "en_US")
        let gb = Locale(identifier: "en_GB")
        let today = d("2026-12-18")
        #expect(CalendarCopy.dayLabel(d("2026-12-10"), today: today, locale: us) == "Thursday, December 10, 2026")
        #expect(CalendarCopy.dayLabel(today, today: today, locale: us) == "Today, Friday, December 18, 2026")
        #expect(CalendarCopy.dayLabel(today, today: today, locale: gb) == "Today, Friday, 18 December 2026")
        #expect(CalendarCopy.entryCount(0) == "No entry")
        #expect(CalendarCopy.entryCount(1) == "1 entry")
        #expect(CalendarCopy.entryCount(3) == "3 entries")
        #expect(CalendarCopy.days(0) == "0 days" && CalendarCopy.days(1) == "1 day")
        #expect(CalendarCopy.days(12) == "12 days")
        #expect(CalendarCopy.since(d("2024-09-01"), locale: us) == "since Sep 1, 2024")
        #expect(CalendarCopy.moveButton(to: d("2026-12-11"), locale: us) == "Move to Friday, December 11")
        // "Move to" uses the timeline header's format.
        #expect(
            CalendarCopy.moveButton(to: d("2026-12-11"), locale: gb)
                == "Move to " + EntryDay.headerTitle("2026-12-11", locale: gb))
        #expect(
            CalendarCopy.moveQuestion(to: d("2026-12-11"), locale: us)
                == "Move this entry to Friday, December 11, 2026?")
        #expect(CalendarCopy.crowdedLink(d("2026-12-12"), count: 2, locale: us) == "Saturday has 2 entries")
        #expect(
            CalendarCopy.allFilled(since: d("2024-09-01"), locale: us)
                == "Every day since September 1, 2024 has an entry.")
    }

    // MARK: Opening a day from the app

    @Test func openDayWhileLockedWaitsForUnlock() async throws {
        let rig = try AppRig()
        let model = rig.model(currentDate: { Self.local("2026-12-18", 21) })
        #expect(model.screen == .locked)
        model.open(day: "2026-12-10")
        #expect(model.habitRoute == nil)
        await model.unlock()
        #expect(model.habitRoute == .newEntry(day: "2026-12-10"))
        model.clearRoute()
        #expect(model.habitRoute == nil)

        // The route is chosen after the unlock, from the entries: a day with an entry opens the entry.
        let repository = try #require(model.repository)
        let saved = try await repository.save(entry("2026-12-09"), original: nil)
        model.lockNow()
        model.open(day: "2026-12-09")
        #expect(model.habitRoute == nil)
        await model.unlock()
        #expect(model.habitRoute == .entry(saved.id))

        // A route the timeline has not shown when the journal locks waits for the next unlock.
        model.lockNow()
        #expect(model.habitRoute == nil)
        await model.unlock()
        #expect(model.habitRoute == .entry(saved.id))
        model.clearRoute()
        // Opened while unlocked, it is there at once.
        model.open(day: "2026-12-11")
        #expect(model.habitRoute == .newEntry(day: "2026-12-11"))
    }

    @Test func openDayIgnoresBadDay() async throws {
        let rig = try AppRig()
        let model = rig.model(currentDate: { Self.local("2026-12-18", 21) })
        model.open(day: "2026-02-31")
        #expect(model.habitRoute == nil)
        await model.unlock()
        #expect(model.habitRoute == nil)
        model.open(day: "2026-12-1")
        #expect(model.habitRoute == nil)
        // An empty future day opens nothing.
        model.open(day: "2026-12-19")
        #expect(model.habitRoute == nil)
        // A bad day asked for while locked does not replace a good one.
        model.lockNow()
        model.open(day: "2026-12-12")
        model.open(day: "x")
        await model.unlock()
        #expect(model.habitRoute == .newEntry(day: "2026-12-12"))
    }

    @Test func calendarLivesWhileUnlocked() async throws {
        let rig = try AppRig()
        let defaults = rig.defaults
        var config = AppConfig(defaults: defaults)
        config.habitStart = "2026-12-01"
        let model = rig.model(currentDate: { Self.local("2026-12-18", 21) })
        #expect(model.calendar == nil)
        await model.unlock()
        let calendar = try #require(model.calendar)
        #expect(calendar.habitStart == "2026-12-01" && calendar.stats.start == d("2026-12-01"))
        model.lockNow()
        #expect(model.calendar == nil)
        await model.unlock()
        #expect(model.calendar != nil && model.calendar !== calendar)
    }
}

/// A set-up app on an in-memory server, for the calendar tests.
@MainActor
private struct AppRig {
    let vault = MemoryVault()
    let api = InMemoryJournalAPI()
    let defaults: UserDefaults
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("CalendarModelTests-\(UUID().uuidString)", isDirectory: true)

    init() throws {
        guard let defaults = UserDefaults(suiteName: "CalendarModelTests-\(UUID().uuidString)") else {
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
        return AppModel(
            vault: vault, config: AppConfig(defaults: defaults), storeDirectory: directory,
            makeAPI: { _, _ in api }, makeKeyringServer: { _, _ in api }, currentDate: currentDate,
            notificationCenter: NotificationCenter(), notifications: FakeNotifications(), marker: .temporary(),
            moodInferrer: nil)
    }
}
