/// Every number of the Stats page, computed once from the entries and today's journal day.
///
/// All counts use journal days (`Entry.day`), never the time an entry was written: an entry written at 00:40 counts for
/// the day before, like it does on the calendar. Days after `today` and strings that are not days count nowhere. The
/// values live in memory only.
public struct JournalStats: Equatable, Sendable {
    public let today: CalendarDay
    /// The calendar's numbers: the streaks, the habit start and the entries per day (conflict copies fill their day).
    public let habit: HabitStats
    public let consistency: ConsistencyStats
    /// Writing time, words, places, moods, photos and "on this day" (conflict copies count nowhere here).
    public let content: ContentStats

    /// `habitStart`: the chosen start of the habit; nil for the automatic one (`HabitStats.automaticStart`).
    public init(entries: [Entry], today: CalendarDay, habitStart: CalendarDay? = nil) {
        let habit = HabitStats(entries: entries, today: today, start: habitStart)
        self.today = today
        self.habit = habit
        consistency = ConsistencyStats(habit: habit)
        content = ContentStats(entries: entries, today: today)
    }

    /// The heat map of `year`, or of the last 12 months (365 days up to today) when `year` is nil. Weeks start on
    /// `firstWeekday` (1 = Sunday … 7 = Saturday; another value means Sunday).
    public func heatMap(year: Int?, firstWeekday: Int) -> HeatMap {
        HeatMap(counts: habit.counts, today: today, year: year, firstWeekday: firstWeekday)
    }
}

/// A month of the Gregorian calendar, as the Stats page counts by month.
public struct StatsMonth: Hashable, Comparable, Sendable {
    public let year: Int
    /// 1 = January … 12 = December.
    public let month: Int

    /// A month out of 1…12 carries into the years next to it: month 13 of 2026 is January 2027, month 0 is December
    /// 2025. A month before January of year 1 becomes January of year 1.
    public init(year: Int, month: Int) {
        var (carry, index) = (month - 1).quotientAndRemainder(dividingBy: 12)
        if index < 0 {
            carry -= 1
            index += 12
        }
        let year = year + carry
        self.year = year >= 1 ? year : 1
        self.month = year >= 1 ? index + 1 : 1
    }

    /// The month of `day`.
    init(_ day: CalendarDay) {
        year = day.year
        month = day.month
    }

    /// The 1st of the month.
    public var firstDay: CalendarDay {
        // Never nil: the init keeps `month` in 1…12 and `year` at 1 or more.
        CalendarDay(year: year, month: month, day: 1) ?? CalendarDay(dayNumber: 0)
    }

    /// The last day of the month.
    var lastDay: CalendarDay {
        firstDay.adding(days: CalendarDay.daysIn(month: month, year: year) - 1)
    }

    /// The month after this one.
    var next: StatsMonth {
        StatsMonth(year: year, month: month + 1)
    }

    public static func < (lhs: StatsMonth, rhs: StatsMonth) -> Bool {
        (lhs.year, lhs.month) < (rhs.year, rhs.month)
    }
}

extension HabitStats {
    /// The habit of `entries`: the days of the entries that are not conflict copies are `entryDays`, the days of the
    /// copies (`Entry.conflictOf` set) are `conflictCopyDays`. A copy fills its day but never makes it crowded.
    public init(entries: [Entry], today: CalendarDay, start: CalendarDay? = nil) {
        var days: [String] = []
        var copyDays: [String] = []
        for entry in entries {
            if entry.conflictOf == nil { days.append(entry.day) } else { copyDays.append(entry.day) }
        }
        self.init(entryDays: days, today: today, start: start, conflictCopyDays: copyDays)
    }
}
