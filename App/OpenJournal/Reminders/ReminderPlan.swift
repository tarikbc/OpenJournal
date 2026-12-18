import Foundation
import OpenJournalCore
import UserNotifications

/// The daily reminder's settings (`AppConfig.reminderSettings`): off until the user turns it on, at 22:30 by default.
struct ReminderSettings: Equatable, Sendable {
    var dailyEnabled: Bool
    /// The time of day, in minutes after midnight (0 ..< 1440). A time before 05:00 is after midnight: it reminds about
    /// the journal day before (the 5 a.m. rule of `EntryDay.journalDay(for:)`).
    var minutes: Int

    static let defaultMinutes = 1350

    static let standard = ReminderSettings(dailyEnabled: false, minutes: defaultMinutes)

    /// `minutes` when it is a time of day, else the default (22:30).
    static func clamped(_ minutes: Int) -> Int {
        (0..<1440).contains(minutes) ? minutes : defaultMinutes
    }
}

/// One local notification for one journal day. Its text has only the date: never entry text.
struct ReminderRequest: Equatable, Sendable {
    let id: String
    /// The journal day ("yyyy-MM-dd") the reminder is about. A tap opens it.
    let day: String
    let title: String
    let body: String
    /// The wall-clock time on this iPhone (year, month, day, hour, minute; no time zone, so it follows the iPhone when
    /// it travels). Nil: deliver now.
    let fireAt: DateComponents?
}

extension UNAuthorizationStatus {
    /// The app may show a reminder.
    var allowsReminders: Bool { self == .authorized || self == .provisional }
}

/// The daily fallback reminder: the app cannot run at 22:30 to check, so it schedules one notification for each of the
/// next 14 journal days that have no entry, and schedules again after each change of the entries.
///
/// One identifier per journal day (`oj.bedtime.yyyy-MM-dd`), shared with the bedtime check: at most one reminder for a
/// journal day. An add with the same identifier replaces a pending one.
enum ReminderPlan {
    static let idPrefix = "oj.bedtime."
    static let daysAhead = 14
    /// A daily time before this (05:00) fires on the next date, after midnight.
    static let earliestSameDayMinutes = EntryDay.dayEndsAtHour * 60
    static let title = "Write about your day"

    static func id(for day: String) -> String { idPrefix + day }

    /// The journal day of a reminder id, or nil (another id, the test reminder).
    static func day(ofID id: String) -> String? {
        guard id.hasPrefix(idPrefix) else { return nil }
        return CalendarDay(String(id.dropFirst(idPrefix.count)))?.text
    }

    /// The daily reminders from today's journal day (at `now`) for `daysAhead` days. A day is left out when it has an
    /// entry, when it is in `alreadyReminded`, or when its time has passed. Empty when the daily reminder is off.
    static func requests(
        daysWithEntries: Set<String>, settings: ReminderSettings, now: Date, alreadyReminded: Set<String> = [],
        timeZone: TimeZone = .current, locale: Locale = .current
    ) -> [ReminderRequest] {
        guard settings.dailyEnabled, let today = CalendarDay(EntryDay.journalDay(for: now, timeZone: timeZone)) else {
            return []
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let minutes = ReminderSettings.clamped(settings.minutes)
        var result: [ReminderRequest] = []
        for offset in 0..<daysAhead {
            let day = today.adding(days: offset)
            guard !daysWithEntries.contains(day.text), !alreadyReminded.contains(day.text) else { continue }
            let date = minutes >= earliestSameDayMinutes ? day : day.adding(days: 1)
            let fireAt = DateComponents(
                year: date.year, month: date.month, day: date.day, hour: minutes / 60, minute: minutes % 60)
            guard let fire = calendar.date(from: fireAt), fire > now else { continue }
            result.append(request(day: day.text, fireAt: fireAt, locale: locale))
        }
        return result
    }

    /// The reminder for journal day `day`: "Write about your day" / "Friday, 18 December has no entry yet." (the date as
    /// the timeline's header shows it, in the iPhone's language unless `locale` is given).
    static func request(day: String, fireAt: DateComponents?, locale: Locale = .current) -> ReminderRequest {
        ReminderRequest(
            id: id(for: day), day: day, title: title,
            body: "\(EntryDay.headerTitle(day, locale: locale)) has no entry yet.", fireAt: fireAt)
    }

    /// Brings the notifications in line with the entries: removes pending reminders that are not in the plan and
    /// delivered reminders of days that now have an entry, then adds the plan. A day that already has a delivered
    /// reminder (or is in `alreadyReminded`) gets no second one.
    static func reschedule(
        daysWithEntries: Set<String>, settings: ReminderSettings, now: Date, alreadyReminded: Set<String> = [],
        center: any NotificationScheduling, timeZone: TimeZone = .current, locale: Locale = .current
    ) async {
        let delivered = await center.deliveredIDs()
        let deliveredDays = Set(delivered.compactMap(day(ofID:)))
        let plan = requests(
            daysWithEntries: daysWithEntries, settings: settings, now: now,
            alreadyReminded: alreadyReminded.union(deliveredDays), timeZone: timeZone, locale: locale)
        let planned = Set(plan.map(\.id))
        let stale = await center.pendingIDs().filter { $0.hasPrefix(idPrefix) && !planned.contains($0) }
        if !stale.isEmpty { await center.removePending(stale) }
        let written = delivered.filter { id in day(ofID: id).map(daysWithEntries.contains) ?? false }
        if !written.isEmpty { await center.removeDelivered(written) }
        guard !plan.isEmpty, await center.authorization().allowsReminders else { return }
        for request in plan {
            try? await center.add(request)
        }
    }
}
