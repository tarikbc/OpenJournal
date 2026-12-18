/// The journaled days of one month inside the counted range.
public struct MonthShare: Equatable, Sendable {
    public let month: StatsMonth
    /// The days with an entry.
    public let journaled: Int
    /// The days of the month inside the counted range.
    public let days: Int

    /// `journaled / days`; 0 when `days` is 0.
    public var share: Double { Shares.share(journaled, of: days) }
}

/// The journaled days of one year inside the counted range.
public struct YearShare: Equatable, Sendable {
    public let year: Int
    public let journaled: Int
    public let days: Int

    /// `journaled / days`; 0 when `days` is 0.
    public var share: Double { Shares.share(journaled, of: days) }
}

/// The journaled days of one weekday inside the counted range.
public struct WeekdayShare: Equatable, Sendable {
    /// 1 = Sunday … 7 = Saturday.
    public let weekday: Int
    public let journaled: Int
    public let days: Int

    /// `journaled / days`; 0 when `days` is 0.
    public var share: Double { Shares.share(journaled, of: days) }
}

/// One day of the heat map.
public struct HeatCell: Equatable, Sendable {
    public let day: CalendarDay
    /// The entries on the day; a conflict copy fills its day, as on the calendar.
    public let count: Int
}

/// The days from `first` through `last` in weeks of 7 cells.
public struct HeatMap: Equatable, Sendable {
    public let first: CalendarDay
    public let last: CalendarDay
    /// From the week of `first` through the week of `last`; each week starts on the first weekday. A day outside
    /// `first…last` is nil. No weeks when `first` is after `last`.
    public let weeks: [[HeatCell?]]

    /// The days with an entry.
    public var filledDays: Int {
        weeks.reduce(0) { total, week in total + week.count(where: { ($0?.count ?? 0) > 0 }) }
    }

    /// The days from `first` through `last` (the cells that are not nil).
    public var dayCount: Int {
        weeks.reduce(0) { total, week in total + week.count(where: { $0 != nil }) }
    }

    /// `year` nil: the 365 days up to `today`. Else 1 January of `year` through the earlier of 31 December and `today`
    /// (no weeks for a year after today, or a year before 1).
    init(counts: [CalendarDay: Int], today: CalendarDay, year: Int?, firstWeekday: Int) {
        var first = today.adding(days: -364)
        var last = today
        if let year {
            if let january = CalendarDay(year: year, month: 1, day: 1),
                let december = CalendarDay(year: year, month: 12, day: 31)
            {
                first = january
                last = min(december, today)
            } else {
                // Not a year of the calendar: an empty range.
                first = today
                last = today.adding(days: -1)
            }
        }
        var weeks: [[HeatCell?]] = []
        if first <= last {
            let weekStart = (1...7).contains(firstWeekday) ? firstWeekday : 1
            var day = first.adding(days: -((first.weekday - weekStart + 7) % 7))
            while day <= last {
                var week: [HeatCell?] = []
                week.reserveCapacity(7)
                for _ in 0..<7 {
                    week.append(day >= first && day <= last ? HeatCell(day: day, count: counts[day] ?? 0) : nil)
                    day = day.adding(days: 1)
                }
                weeks.append(week)
            }
        }
        self.first = first
        self.last = last
        self.weeks = weeks
    }
}

/// How regularly the journal is kept.
///
/// The counted range runs from the habit start through yesterday, plus today once it has an entry: today is not over,
/// so an empty today never lowers a share. A day counts as journaled when it has an entry or a conflict copy (the
/// calendar's rule). Days after today count nowhere.
public struct ConsistencyStats: Equatable, Sendable {
    /// The days up to today with an entry, from any day (also before the habit start).
    public let journaledDays: Int
    /// The first day with an entry up to today.
    public let firstDay: CalendarDay?
    /// The habit start (`HabitStats.start`): the first counted day.
    public let start: CalendarDay?
    /// The last counted day: today when it has an entry, else yesterday. Nil when nothing is counted (no start, or the
    /// start is after that day).
    public let lastCounted: CalendarDay?
    /// Each month from the month of `start` through the month of `lastCounted`, oldest first. Empty when nothing is
    /// counted.
    public let months: [MonthShare]
    /// Each year from the year of `start` through the year of `lastCounted`, oldest first.
    public let years: [YearShare]
    /// Weekdays 1 (Sunday) … 7 (Saturday), always 7 values.
    public let weekdays: [WeekdayShare]
    /// The weekday with the highest share, among the weekdays with counted days; a tie goes to the lower weekday
    /// number. Nil when every such weekday has the same share.
    public let strongestWeekday: Int?
    /// The weekday with the lowest share; the same rules as `strongestWeekday`.
    public let weakestWeekday: Int?
    /// The years with an entry up to today, newest first.
    public let entryYears: [Int]

    init(habit: HabitStats) {
        let today = habit.today
        // The days up to today with an entry, oldest first.
        let filled = habit.counts.compactMap { $0.key <= today && $0.value > 0 ? $0.key : nil }.sorted()
        journaledDays = filled.count
        firstDay = filled.first
        start = habit.start
        var newestYears: [Int] = []
        for day in filled.reversed() where newestYears.last != day.year { newestYears.append(day.year) }
        entryYears = newestYears

        let last = habit.counts[today, default: 0] > 0 ? today : today.adding(days: -1)
        guard let start = habit.start, start <= last else {
            lastCounted = nil
            months = []
            years = []
            weekdays = (1...7).map { WeekdayShare(weekday: $0, journaled: 0, days: 0) }
            strongestWeekday = nil
            weakestWeekday = nil
            return
        }
        lastCounted = last

        var monthJournaled: [StatsMonth: Int] = [:]
        var yearJournaled: [Int: Int] = [:]
        var weekdayJournaled = [Int](repeating: 0, count: 8)
        for day in filled where day >= start && day <= last {
            monthJournaled[StatsMonth(day), default: 0] += 1
            yearJournaled[day.year, default: 0] += 1
            weekdayJournaled[day.weekday] += 1
        }

        /// The days of `from…through` inside the counted range.
        func countedDays(_ from: CalendarDay, _ through: CalendarDay) -> Int {
            max(from, start).days(to: min(through, last)) + 1
        }

        var monthShares: [MonthShare] = []
        var month = StatsMonth(start)
        while month <= StatsMonth(last) {
            let days = countedDays(month.firstDay, month.lastDay)
            monthShares.append(MonthShare(month: month, journaled: monthJournaled[month] ?? 0, days: days))
            month = month.next
        }
        months = monthShares

        years = (start.year...last.year).map { year in
            let days = countedDays(StatsMonth(year: year, month: 1).firstDay, StatsMonth(year: year, month: 12).lastDay)
            return YearShare(year: year, journaled: yearJournaled[year] ?? 0, days: days)
        }

        let length = start.days(to: last) + 1
        let weekdayShares = (1...7).map { weekday in
            // The days from the start to the first day of this weekday.
            let offset = (weekday - start.weekday + 7) % 7
            let days = offset < length ? (length - offset - 1) / 7 + 1 : 0
            return WeekdayShare(weekday: weekday, journaled: weekdayJournaled[weekday], days: days)
        }
        weekdays = weekdayShares

        // Shares compared with whole numbers, so two equal shares are always equal.
        func higher(_ a: WeekdayShare, _ b: WeekdayShare) -> Bool {
            a.journaled * b.days > b.journaled * a.days
        }
        let counted = weekdayShares.filter { $0.days > 0 }
        var strongest = counted.first
        var weakest = counted.first
        for share in counted.dropFirst() {
            if let best = strongest, higher(share, best) { strongest = share }
            if let worst = weakest, higher(worst, share) { weakest = share }
        }
        if let strongest, let weakest, higher(strongest, weakest) {
            strongestWeekday = strongest.weekday
            weakestWeekday = weakest.weekday
        } else {
            strongestWeekday = nil
            weakestWeekday = nil
        }
    }
}

private enum Shares {
    static func share(_ journaled: Int, of days: Int) -> Double {
        days == 0 ? 0 : Double(journaled) / Double(days)
    }
}
