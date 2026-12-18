import Foundation
import OpenJournalCore

/// Converts between `Entry.day` ("yyyy-MM-dd") and a `Date` at local noon. Noon keeps the day right in zones
/// where DST skips midnight.
///
/// A day is a journal day: what the entry is about, not the moment it was written. The timeline groups, orders and
/// labels entries by it, never by `createdAt`.
enum EntryDay {
    private static func calendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    static func date(from day: String) -> Date? {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
            let year = Int(parts[0]), let month = Int(parts[1]), let dayOfMonth = Int(parts[2])
        else { return nil }
        let calendar = calendar()
        let components = DateComponents(year: year, month: month, day: dayOfMonth, hour: 12)
        guard let date = calendar.date(from: components) else { return nil }
        // Reject 2026-02-31 and the like: the date must read back as the same day.
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        guard back.year == year, back.month == month, back.day == dayOfMonth else { return nil }
        return date
    }

    static func string(from date: Date) -> String {
        let c = calendar().dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    /// The hour a journal day ends. An entry is about a day, not about the moment it is written: an entry started
    /// before this hour belongs to the day before, because it is the evening entry written after midnight.
    static let dayEndsAtHour = 5

    /// The day a new entry started at `now` is about (see `dayEndsAtHour`).
    static func journalDay(for now: Date) -> String {
        journalDay(for: now, timeZone: .current)
    }

    /// The journal day at `now` on a clock in `timeZone`.
    static func journalDay(for now: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let moment = calendar.component(.hour, from: now) < dayEndsAtHour
            ? calendar.date(byAdding: .day, value: -1, to: now) ?? now : now
        let c = calendar.dateComponents([.year, .month, .day], from: moment)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    /// Whole days from `day` to `today` (positive: `day` is in the past). Nil when either is not a day.
    static func daysBefore(_ day: String, today: String) -> Int? {
        guard let start = date(from: day), let end = date(from: today) else { return nil }
        return calendar().dateComponents([.day], from: start, to: end).day
    }

    /// The day as the timeline shows it, next to journal day `today`: "Today", "Yesterday", the weekday within the
    /// last week, "16 December" in the same year, "16 December 2019" before (in the iPhone's language).
    static func relativeTitle(_ day: String, today: String) -> String {
        guard let date = date(from: day) else { return day }
        switch daysBefore(day, today: today) {
        case 0: return "Today"
        case 1: return "Yesterday"
        case .some(2...6): return date.formatted(.dateTime.weekday(.wide))
        default:
            if day.prefix(4) == today.prefix(4) { return date.formatted(.dateTime.day().month(.wide)) }
            return date.formatted(.dateTime.day().month(.wide).year())
        }
    }

    /// "Tuesday, 16 December" for the timeline's header (in the iPhone's language unless `locale` is given).
    static func headerTitle(_ day: String, locale: Locale = .current) -> String {
        guard let date = date(from: day) else { return day }
        return date.formatted(.dateTime.weekday(.wide).day().month(.wide).locale(locale))
    }

    /// "Tuesday, 16 December 2026" for the reading view and the calendar.
    static func longTitle(_ day: String, locale: Locale = .current) -> String {
        guard let date = date(from: day) else { return day }
        return date.formatted(.dateTime.weekday(.wide).day().month(.wide).year().locale(locale))
    }

    /// A new entry's title: "Friday, 18 Dec 2026". Always the weekday, a comma, the day of the month, the short month
    /// and the year, in this order: the language (`locale`, the iPhone's unless given) gives only the names, because
    /// its own date format would reorder them or drop the comma. Gregorian calendar; the calendar day itself is
    /// formatted (at noon GMT), so no time zone moves it. Nil for a string that is not a day.
    static func defaultTitle(for day: String, locale: Locale = .current) -> String? {
        guard let parsed = CalendarDay(day) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard let noon = calendar.date(
            from: DateComponents(year: parsed.year, month: parsed.month, day: parsed.day, hour: 12))
        else { return nil }
        let style = Date.VerbatimFormatStyle(
            format: "\(weekday: .wide), \(day: .defaultDigits) \(month: .abbreviated) \(year: .defaultDigits)",
            locale: locale, timeZone: .gmt, calendar: calendar)
        return noon.formatted(style)
    }

    /// The title still is `day`'s default title: empty, or `defaultTitle(for: day)` (spaces around it do not count).
    /// Such a title is not something the user wrote: it alone does not make an entry worth keeping, and it follows the
    /// entry to another day.
    static func isDefaultTitle(_ title: String?, of day: String, locale: Locale = .current) -> Bool {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == defaultTitle(for: day, locale: locale)
    }

    /// The title is `day`'s default title (spaces around it do not count), and not empty: the title already says the
    /// date, so the timeline card, the list rows and the reading view leave out their own date. A typed title, no title
    /// and another day's default title keep it.
    static func isDateTitle(_ title: String?, of day: String, locale: Locale = .current) -> Bool {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && isDefaultTitle(trimmed, of: day, locale: locale)
    }

    /// The title of an entry whose day changes from `oldDay` to `newDay`: `newDay`'s default title when `title` is
    /// still `oldDay`'s default. A title the user typed never changes. An empty title stays empty unless `fillsEmpty`
    /// (a new entry, which starts with its day's title). The same day changes nothing.
    static func movedTitle(
        _ title: String, from oldDay: String, to newDay: String, fillsEmpty: Bool, locale: Locale = .current
    ) -> String {
        let isEmpty = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard newDay != oldDay, isDefaultTitle(title, of: oldDay, locale: locale), !isEmpty || fillsEmpty,
            let moved = defaultTitle(for: newDay, locale: locale)
        else { return title }
        return moved
    }

    /// "Tuesday".
    static func weekdayTitle(_ day: String, locale: Locale = .current) -> String {
        guard let date = date(from: day) else { return day }
        return date.formatted(.dateTime.weekday(.wide).locale(locale))
    }

    /// The date in the iPhone's abbreviated or long style: "16 Dec 2026", "16 December 2026".
    static func dateTitle(_ day: String, style: Date.FormatStyle.DateStyle, locale: Locale = .current) -> String {
        guard let date = date(from: day) else { return day }
        return date.formatted(Date.FormatStyle(date: style, time: .omitted, locale: locale))
    }

    /// Today's journal day (`journalDay(for:)`) as a calendar day.
    static func journalCalendarDay(for now: Date) -> CalendarDay {
        guard let day = CalendarDay(journalDay(for: now)) else {
            preconditionFailure("journalDay(for:) always gives yyyy-MM-dd")
        }
        return day
    }

    /// The time the entry was written ("18:42"), in its own time zone, when that moment fits its journal day: on that
    /// day, or on the next day before `dayEndsAtHour`. Nil otherwise (an entry moved to another day, or an imported
    /// entry whose time is not known), so the reading view never shows a time from another day. Nil for an Apple
    /// Journal entry (`EntryCardContent.isImported`): its `createdAt` is a photo's capture time or 21:00, not when it
    /// was written.
    static func timeText(of entry: Entry) -> String? {
        guard !EntryCardContent.isImported(entry) else { return nil }
        let zone = TimeZone(identifier: entry.timeZone) ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day, .hour], from: entry.createdAt)
        let written = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        let fits = written == entry.day
            || ((parts.hour ?? 0) < dayEndsAtHour && daysBefore(entry.day, today: written) == 1)
        guard fits else { return nil }
        var style = Date.FormatStyle.dateTime.hour().minute()
        style.timeZone = zone
        return entry.createdAt.formatted(style)
    }
}
