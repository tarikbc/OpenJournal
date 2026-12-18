import Foundation
import Observation
import OpenJournalCore

/// The Stats page's numbers (G4): `JournalStats` of the open journal, counted when the page opens.
///
/// A count reads a snapshot of the repository's decrypted entries, today's journal day on the app clock
/// (`EntryDay.journalCalendarDay(for:)`) and the calendar's habit start, and runs off the main actor. A newer count
/// always wins: an older one that ends later never shows. While stats show, a new count keeps them on screen until it
/// ends.
///
/// The stats live in memory only: nothing here writes to disk, logs or the settings. The app makes this model at
/// unlock; the lock calls `clear()` and drops it, so a page that still holds the model shows nothing, reads no entry
/// and never counts again.
@MainActor @Observable
final class StatsModel {
    enum State: Equatable {
        /// Nothing counted (before the first count, and after the lock).
        case idle
        /// The first count runs.
        case counting
        case ready(JournalStats)
    }

    private(set) var state: State = .idle

    /// The open journal; nil after `clear()`.
    @ObservationIgnored private var repository: JournalRepository?
    @ObservationIgnored private let habitStart: @MainActor () -> String?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let compute: @Sendable ([Entry], CalendarDay, CalendarDay?) -> JournalStats
    /// Bumped by each count and by `clear()`: only the count of the current generation shows its stats.
    @ObservationIgnored private var generation = 0

    /// `habitStart`: the calendar's chosen start ("yyyy-MM-dd"), or nil for the automatic one. `compute` is for tests.
    init(
        repository: JournalRepository, habitStart: @escaping @MainActor () -> String?,
        now: @escaping () -> Date = Date.init,
        compute: @escaping @Sendable ([Entry], CalendarDay, CalendarDay?) -> JournalStats = {
            JournalStats(entries: $0, today: $1, habitStart: $2)
        }
    ) {
        self.repository = repository
        self.habitStart = habitStart
        self.now = now
        self.compute = compute
    }

    /// Counts the entries as they are now. Nothing after `clear()`.
    func refresh() async {
        guard let repository else { return }
        generation += 1
        let mine = generation
        let entries = repository.entries
        let today = EntryDay.journalCalendarDay(for: now())
        let start = habitStart().flatMap { CalendarDay($0) }
        if case .ready = state {} else { state = .counting }
        let compute = compute
        let stats = await Task.detached(priority: .userInitiated) { compute(entries, today, start) }.value
        // A newer count, or the lock, came in while this one ran: its stats never show.
        guard mine == generation else { return }
        state = .ready(stats)
    }

    /// The journal locked: no stats, no entries, and no count from now on (a running one never shows).
    func clear() {
        generation += 1
        repository = nil
        state = .idle
    }

    /// The entry with `id` in the open journal, for a row's title or text; nil when it is gone, and after `clear()`.
    func entry(_ id: UUID) -> Entry? {
        repository?.entries.first { $0.id == id }
    }
}

/// The Stats page's words. Numbers and dates follow the iPhone's language (`locale` is for tests).
enum StatsCopy {
    static let writingTimeMissing = "Writing times show after 7 entries written in OpenJournal."

    /// "86%".
    static func percent(_ share: Double, locale: Locale = .current) -> String {
        share.formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }

    /// "You usually write around 22:00." ("10:00 PM" in a 12-hour language).
    static func usualHour(_ hour: Int, locale: Locale = .current) -> String {
        "You usually write around \(hourText(hour, locale: locale))."
    }

    /// "1 year ago", "7 years ago".
    static func yearsAgo(_ years: Int) -> String {
        years == 1 ? "1 year ago" : "\(years) years ago"
    }

    /// "1 word", "1,234 words".
    static func words(_ count: Int, locale: Locale = .current) -> String {
        count == 1 ? "1 word" : "\(count.formatted(.number.locale(locale))) words"
    }

    /// The name of weekday `weekday` (1 = Sunday … 7 = Saturday): "Sunday".
    static func weekdayName(_ weekday: Int, locale: Locale = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        let names = calendar.standaloneWeekdaySymbols
        return names[(weekday - 1 + 7) % 7]
    }

    /// "13 of 15 days", "1 of 1 day".
    static func dayShare(journaled: Int, days: Int) -> String {
        "\(journaled) of \(days) \(days == 1 ? "day" : "days")"
    }

    /// "Counted from your habit start, Sep 1, 2024. Today counts once it has an entry."
    static func countedFrom(_ start: CalendarDay, locale: Locale = .current) -> String {
        let date = EntryDay.dateTitle(start.text, style: .abbreviated, locale: locale)
        return "Counted from your habit start, \(date). Today counts once it has an entry."
    }

    /// "22:00", "10:00 PM": a clock hour in the iPhone's time format.
    static func hourText(_ hour: Int, locale: Locale = .current) -> String {
        hourDate(hour).formatted(hourStyle(locale: locale).hour().minute())
    }

    /// "22", "10 PM": a clock hour for a chart's axis.
    static func hourMark(_ hour: Int, locale: Locale = .current) -> String {
        hourDate(hour).formatted(hourStyle(locale: locale).hour())
    }

    // MARK: Private

    private static let utc = TimeZone(identifier: "UTC") ?? .gmt

    /// A moment at `hour`:00 on 1 January 2001 in UTC: only its clock hour is shown.
    private static func hourDate(_ hour: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: TimeInterval(((hour % 24) + 24) % 24 * 3_600))
    }

    private static func hourStyle(locale: Locale) -> Date.FormatStyle {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return Date.FormatStyle(locale: locale, calendar: calendar, timeZone: utc)
    }
}
