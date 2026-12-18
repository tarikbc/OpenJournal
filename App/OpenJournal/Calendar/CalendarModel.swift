import Foundation
import Observation
import OpenJournalCore

/// The calendar's state: the journal days of the entries, the streaks, the days to fill, and moving an entry of a
/// crowded day to an empty day next to it.
///
/// Every count uses the entries' journal days (`Entry.day`), never the time an entry was written or saved. "Today" is
/// the journal day now (`EntryDay.journalDay(for:)`: before 5 a.m. it is the day before). The app makes this model at
/// unlock and drops it on lock. It holds no entry text of its own; it reads the open repository.
@MainActor @Observable
final class CalendarModel {
    enum MoveError: Error, Equatable {
        /// An entry never moves to a day after today.
        case futureDay
    }

    /// Today's journal day. `refreshToday()` moves it at 5 a.m.
    private(set) var today: CalendarDay
    /// 1 = Sunday … 7 = Saturday: the first column of the month grid.
    let firstWeekday: Int

    @ObservationIgnored private let repository: JournalRepository
    @ObservationIgnored private var config: AppConfig
    @ObservationIgnored private let now: () -> Date
    /// The language of the default title (`EntryDay.defaultTitle`): the iPhone's, or a test's.
    @ObservationIgnored private let locale: Locale
    /// The chosen start, as `habitStart` shows it.
    private var chosenStart: String?

    init(
        repository: JournalRepository, config: AppConfig, now: @escaping () -> Date = Date.init,
        firstWeekday: Int = Calendar.current.firstWeekday, locale: Locale = .current
    ) {
        self.repository = repository
        self.config = config
        self.now = now
        self.firstWeekday = firstWeekday
        self.locale = locale
        today = EntryDay.journalCalendarDay(for: now())
        chosenStart = config.habitStart
    }

    /// The chosen first day of the habit ("yyyy-MM-dd"), or nil for the automatic one. Saved in the settings at once;
    /// a value that is not a day is stored as nil.
    var habitStart: String? {
        get { chosenStart }
        set {
            config.habitStart = newValue
            chosenStart = config.habitStart
        }
    }

    /// The streaks and the days to fill now. Computed from the repository's entries on each read: read it once per
    /// screen update. Conflict copies fill their day but never make it crowded.
    var stats: HabitStats {
        var days: [String] = []
        var copyDays: [String] = []
        for entry in repository.entries {
            if entry.conflictOf == nil { days.append(entry.day) } else { copyDays.append(entry.day) }
        }
        return HabitStats(
            entryDays: days, today: today, start: chosenStart.flatMap { CalendarDay($0) }, conflictCopyDays: copyDays)
    }

    /// The months the calendar shows: from the month of the habit start or of the first entry up to today (the
    /// earlier one) through today's month. Only today's month when there is neither.
    var months: [MonthGrid] {
        Self.months(for: stats, firstWeekday: firstWeekday)
    }

    static func months(for stats: HabitStats, firstWeekday: Int) -> [MonthGrid] {
        let firstEntry = stats.counts.keys.filter { $0 <= stats.today }.min()
        let from = [stats.start, firstEntry].compactMap { $0 }.min().map { min($0, stats.today) } ?? stats.today
        return MonthGrid.months(from: from, through: stats.today, firstWeekday: firstWeekday)
    }

    /// Moves `today` when the journal day changed (at 5 a.m.).
    func refreshToday() {
        let day = EntryDay.journalCalendarDay(for: now())
        if day != today { today = day }
    }

    /// The entries of `day`, in the timeline's order.
    func entries(on day: CalendarDay) -> [Entry] {
        let text = day.text
        return repository.entries.filter { $0.day == text }
    }

    /// Where a tap on `day` goes (`route(for:entries:today:)`).
    func route(for day: CalendarDay) -> JournalRoute? {
        Self.route(for: day.text, entries: repository.entries, today: today.text)
    }

    /// Moves `entry` (as shown) to `day`: the same entry with another journal day, stored as a normal local edit that
    /// syncs. A title that is still the old day's default title becomes the new day's; a typed title and no title stay
    /// (`EntryDay.movedTitle`). It never makes a conflict copy: when the stored entry changed since it was shown, it
    /// throws `JournalRepositoryError.changedSinceShown` and changes nothing.
    @discardableResult
    func move(_ entry: Entry, to day: CalendarDay) async throws -> Entry {
        guard day <= today else { throw MoveError.futureDay }
        var moved = entry
        moved.day = day.text
        moved.title = entry.title.map {
            EntryDay.movedTitle($0, from: entry.day, to: day.text, fillsEmpty: false, locale: locale)
        }
        return try await repository.replace(entry, with: moved)
    }

    /// The days `entry` can move to ("Move to <day>"): the empty days next to its day when that day is crowded. None
    /// for a conflict copy: it is a second version of an entry, not an entry put on the wrong day.
    static func moveTargets(for entry: Entry, stats: HabitStats) -> [CalendarDay] {
        guard entry.conflictOf == nil, let day = CalendarDay(entry.day), stats.crowdedDays.contains(day) else {
            return []
        }
        return stats.emptyNeighbours(of: day)
    }

    /// An empty day up to today opens a new entry on it; a day with one entry opens that entry; a day with more opens
    /// the list of the day. Nil for an empty future day and for a string that is not a day.
    static func route(for day: String, entries: [Entry], today: String) -> JournalRoute? {
        guard let target = CalendarDay(day), let todayDay = CalendarDay(today) else { return nil }
        let text = target.text
        var first: Entry?
        var count = 0
        for entry in entries where entry.day == text {
            if first == nil { first = entry }
            count += 1
            if count > 1 { return .day(text) }
        }
        if let first { return .entry(first.id) }
        return target > todayDay ? nil : .newEntry(day: text)
    }
}

/// The calendar's words. Dates follow the iPhone's language (`locale` is for tests); the formats are the timeline's
/// (`EntryDay`).
enum CalendarCopy {
    /// "Thursday, 10 December 2026"; "Today, Friday, 18 December 2026" for today.
    static func dayLabel(_ day: CalendarDay, today: CalendarDay, locale: Locale = .current) -> String {
        let long = EntryDay.longTitle(day.text, locale: locale)
        return day == today ? "Today, \(long)" : long
    }

    /// "No entry", "1 entry", "3 entries".
    static func entryCount(_ count: Int) -> String {
        switch count {
        case 0: "No entry"
        case 1: "1 entry"
        default: "\(count) entries"
        }
    }

    /// "1 day", "12 days".
    static func days(_ count: Int) -> String {
        count == 1 ? "1 day" : "\(count) days"
    }

    /// "since 1 Sep 2024".
    static func since(_ start: CalendarDay, locale: Locale = .current) -> String {
        "since \(EntryDay.dateTitle(start.text, style: .abbreviated, locale: locale))"
    }

    /// "Move to Friday, 11 December" (the timeline header's format).
    static func moveButton(to day: CalendarDay, locale: Locale = .current) -> String {
        "Move to \(EntryDay.headerTitle(day.text, locale: locale))"
    }

    /// "Move this entry to Friday, 11 December 2026?"
    static func moveQuestion(to day: CalendarDay, locale: Locale = .current) -> String {
        "Move this entry to \(EntryDay.longTitle(day.text, locale: locale))?"
    }

    /// "Saturday has 2 entries".
    static func crowdedLink(_ day: CalendarDay, count: Int, locale: Locale = .current) -> String {
        "\(EntryDay.weekdayTitle(day.text, locale: locale)) has \(count) entries"
    }

    /// "Every day since 1 September 2024 has an entry."
    static func allFilled(since start: CalendarDay, locale: Locale = .current) -> String {
        "Every day since \(EntryDay.dateTitle(start.text, style: .long, locale: locale)) has an entry."
    }
}
