import Foundation
import OpenJournalCore

/// The journal day on a clock: a journal day ends at 05:00, so before 05:00 it is still the day before. The app
/// (`EntryDay.journalDay(for:)`) and the widgets use this one rule.
enum JournalClock {
    /// The hour a journal day ends. An entry is about a day, not about the moment it is written: an entry started
    /// before this hour belongs to the day before, because it is the evening entry written after midnight.
    static let dayEndsAtHour = 5

    /// The journal day at `now` on a clock in `timeZone`.
    static func journalDay(for now: Date, timeZone: TimeZone = .current) -> CalendarDay {
        let calendar = gregorian(timeZone)
        let moment = calendar.component(.hour, from: now) < dayEndsAtHour
            ? calendar.date(byAdding: .day, value: -1, to: now) ?? now : now
        let c = calendar.dateComponents([.year, .month, .day], from: moment)
        guard let day = CalendarDay(year: c.year ?? 0, month: c.month ?? 0, day: c.day ?? 0) else {
            preconditionFailure("a Gregorian date is always a day")
        }
        return day
    }

    /// The next midnight and the next end of a journal day (05:00) after `now`, in time order: the moments a widget
    /// changes without the app. A time that a clock change skips moves to the next time that exists.
    static func rollovers(after now: Date, timeZone: TimeZone = .current) -> [Date] {
        let calendar = gregorian(timeZone)
        return [0, dayEndsAtHour].compactMap {
            calendar.nextDate(
                after: now, matching: DateComponents(hour: $0, minute: 0, second: 0), matchingPolicy: .nextTime)
        }
        .sorted()
    }

    private static func gregorian(_ timeZone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }
}

/// The widgets' link into the app.
enum JournalLink {
    static let scheme = "openjournal"
    /// Opens today's journal day after Face ID: its entry, or a new entry (`AppModel.open(url:)`).
    static let today = URL(string: "openjournal://today")!

    /// `openjournal://today` (any case of the scheme and the host, nothing after it).
    static func isToday(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme && url.host()?.lowercased() == "today"
            && (url.path().isEmpty || url.path() == "/") && url.query() == nil && url.fragment() == nil
    }
}

/// What the widgets show at one moment, from the plain day marker only (`HabitMarker`): whether today's journal day
/// has an entry, the current streak, and the last 7 journal days. Never entry text, titles, places or photos.
///
/// Today does not break the streak until it ends (05:00 the next morning), the calendar's rule (`HabitStats`). The
/// marker holds the streak as the app computed it on `streakEnd`; when the app has not run since:
/// - `streakEnd` is today (or later, after a clock change): the streak as stored.
/// - `streakEnd` is yesterday: the stored streak still holds when yesterday has an entry (it runs through yesterday,
///   and today is not over); when yesterday has none, its day is over and the streak is 0.
/// - `streakEnd` is older: a day with no entry ended since, so the streak is 0.
struct JournalGlance: Equatable, Sendable {
    /// One journal day of the last 7.
    struct Dot: Equatable, Sendable, Identifiable {
        let day: CalendarDay
        let written: Bool
        let isToday: Bool

        var id: String { day.text }
    }

    let today: CalendarDay
    let todayWritten: Bool
    let streak: Int
    /// Today − 6 through today, oldest first.
    let dots: [Dot]

    init(marker: HabitMarker.Content, today: CalendarDay) {
        let days = Set(marker.days)
        self.today = today
        todayWritten = days.contains(today.text)
        streak = Self.streak(marker, days: days, today: today)
        dots = (0..<HabitMarker.keptDays).reversed().map { back in
            let day = today.adding(days: -back)
            return Dot(day: day, written: days.contains(day.text), isToday: back == 0)
        }
    }

    /// The glance at `date` (its journal day on `timeZone`'s clock).
    init(marker: HabitMarker.Content, at date: Date, timeZone: TimeZone = .current) {
        self.init(marker: marker, today: JournalClock.journalDay(for: date, timeZone: timeZone))
    }

    /// The streak to show on `today` (see the type's rules).
    private static func streak(_ marker: HabitMarker.Content, days: Set<String>, today: CalendarDay) -> Int {
        guard let stored = marker.streak, stored > 0, let end = marker.streakEnd.flatMap(CalendarDay.init) else {
            return 0
        }
        switch end.days(to: today) {
        case ...0: return stored
        case 1: return days.contains(end.text) ? stored : 0
        default: return 0
        }
    }

    /// A widget's timeline: the glance now, at the next midnight and at the next end of the journal day (05:00), in
    /// time order. WidgetKit asks again after the last one.
    static func timeline(marker: HabitMarker.Content, now: Date, timeZone: TimeZone = .current) -> [(
        date: Date, glance: JournalGlance
    )] {
        ([now] + JournalClock.rollovers(after: now, timeZone: timeZone)).map {
            (date: $0, glance: JournalGlance(marker: marker, at: $0, timeZone: timeZone))
        }
    }

    /// For the widget gallery's placeholder (shown redacted): no real data.
    static let sample = JournalGlance(
        marker: HabitMarker.Content(
            days: ["2026-12-13", "2026-12-14", "2026-12-16", "2026-12-17", "2026-12-18", "2026-12-19"],
            lastNudgedDay: nil, streak: 4, streakEnd: "2026-12-19"),
        today: CalendarDay(year: 2026, month: 12, day: 19)!)

    // MARK: Copy

    /// "Today ✓" or "Write today".
    var todayText: String { todayWritten ? "Today ✓" : "Write today" }

    /// "26 days", "1 day" or "No streak".
    var streakText: String { Self.streakText(streak) }

    static func streakText(_ streak: Int) -> String {
        switch streak {
        case ...0: "No streak"
        case 1: "1 day"
        default: "\(streak) days"
        }
    }

    /// The Lock screen's line: "Journal: today ✓" or "Journal: write today".
    var inlineText: String { todayWritten ? "Journal: today ✓" : "Journal: write today" }

    /// What VoiceOver reads for the widgets: "Today is written. Streak: 26 days." or "Today is not written yet. No
    /// streak."
    var accessibilityText: String {
        (todayWritten ? "Today is written." : "Today is not written yet.")
            + (streak > 0 ? " Streak: \(streakText)." : " No streak.")
    }

    /// The weekday initial of `day` ("M"), in the iPhone's language unless `calendar` says another.
    static func initial(of day: CalendarDay, calendar: Calendar = .current) -> String {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        return symbols.indices.contains(day.weekday - 1) ? symbols[day.weekday - 1] : ""
    }
}
