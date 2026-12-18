/// How one day of the calendar shows.
public enum DayState: Equatable, Sendable {
    /// The day has entries (also a day before the habit start, and a future day).
    case filled(count: Int)
    /// An empty day from the habit start to yesterday.
    case toFill
    /// Today, with no entry yet. Today is not over, so it is not a day to fill.
    case open
    /// An empty day before the habit start (or any empty past day when there is no start).
    case beforeStart
    /// An empty day after today.
    case future
}

/// The journaling habit, from the journal days of the entries (`Entry.day`) and today's journal day.
///
/// Days after `today` show in `counts` and `state(of:)` only: they never count for a streak, the start or the days to
/// fill. Everything is computed once, in time proportional to the number of days from the first entry to today.
public struct HabitStats: Equatable, Sendable {
    /// The longest run of empty days that does not split a stretch of entries (for the automatic start).
    public static let maxBreak = 14

    public let today: CalendarDay
    /// The entries on each day (future days too). Strings that are not journal days are left out.
    public let counts: [CalendarDay: Int]
    /// The first day of the stretch with the most entry days, where no break is longer than `maxBreak` days; of two
    /// such stretches, the later one. Nil without entries up to today.
    public let automaticStart: CalendarDay?
    /// The chosen start, else `automaticStart`.
    public let start: CalendarDay?
    /// The days in a row with an entry up to today, or up to yesterday while today has no entry.
    public let currentStreak: Int
    /// The longest run of days in a row with an entry, up to today.
    public let longestStreak: Int
    /// The empty days from `start` to yesterday, newest first.
    public let daysToFill: [CalendarDay]
    /// Days from `start` to yesterday with two or more entries next to an empty day (`.toFill` or `.open`): the
    /// mistake of an entry put on the wrong day. Conflict copies do not count here.
    public let crowdedDays: Set<CalendarDay>

    /// `entryDays`: the journal days of the entries that are not conflict copies. `conflictCopyDays`: the journal days
    /// of the conflict copies (`Entry.conflictOf` set). A copy fills its day like any entry, but never makes it
    /// crowded: it is a second version of an entry, not an entry put on the wrong day.
    public init(
        entryDays: [String], today: CalendarDay, start chosenStart: CalendarDay? = nil, conflictCopyDays: [String] = []
    ) {
        var counts: [CalendarDay: Int] = [:]
        for text in entryDays {
            if let day = CalendarDay(text) { counts[day, default: 0] += 1 }
        }
        // The entries that can be on the wrong day: the crowded check counts only these.
        let movable = counts
        for text in conflictCopyDays {
            if let day = CalendarDay(text) { counts[day, default: 0] += 1 }
        }
        let todayNumber = today.dayNumber
        // Distinct entry days up to today, oldest first, as day numbers.
        let past = counts.keys.map(\.dayNumber).filter { $0 <= todayNumber }.sorted()
        let filled = Set(past)

        let automatic = Self.automaticStart(past)
        let start = chosenStart ?? automatic.map(CalendarDay.init(dayNumber:))

        var longest = 0
        var run = 0
        var previous: Int?
        for number in past {
            run = previous.map { number - $0 == 1 } == true ? run + 1 : 1
            longest = max(longest, run)
            previous = number
        }

        var current = 0
        var cursor = filled.contains(todayNumber) ? todayNumber : todayNumber - 1
        while filled.contains(cursor) {
            current += 1
            cursor -= 1
        }

        var toFill: [CalendarDay] = []
        if let startNumber = start?.dayNumber, startNumber < todayNumber {
            toFill.reserveCapacity(todayNumber - startNumber)
            for number in stride(from: todayNumber - 1, through: startNumber, by: -1) where !filled.contains(number) {
                toFill.append(CalendarDay(dayNumber: number))
            }
        }

        self.today = today
        self.counts = counts
        self.automaticStart = automatic.map(CalendarDay.init(dayNumber:))
        self.start = start
        currentStreak = current
        longestStreak = longest
        daysToFill = toFill
        var crowded: Set<CalendarDay> = []
        if let start {
            for (day, count) in movable where count >= 2 && day >= start && day < today {
                if Self.isEmpty(day.adding(days: -1), counts: counts, today: today, start: start)
                    || Self.isEmpty(day.adding(days: 1), counts: counts, today: today, start: start)
                {
                    crowded.insert(day)
                }
            }
        }
        crowdedDays = crowded
    }

    public func state(of day: CalendarDay) -> DayState {
        Self.state(of: day, counts: counts, today: today, start: start)
    }

    /// The day before and the day after `day` when they are `.toFill` or `.open`, oldest first: where an entry of a
    /// crowded day can move.
    public func emptyNeighbours(of day: CalendarDay) -> [CalendarDay] {
        [day.adding(days: -1), day.adding(days: 1)].filter {
            Self.isEmpty($0, counts: counts, today: today, start: start)
        }
    }

    // MARK: Rules

    private static func state(
        of day: CalendarDay, counts: [CalendarDay: Int], today: CalendarDay, start: CalendarDay?
    ) -> DayState {
        if let count = counts[day], count > 0 { return .filled(count: count) }
        if day > today { return .future }
        if day == today { return .open }
        guard let start, day >= start else { return .beforeStart }
        return .toFill
    }

    /// `.toFill` or `.open`.
    private static func isEmpty(
        _ day: CalendarDay, counts: [CalendarDay: Int], today: CalendarDay, start: CalendarDay?
    ) -> Bool {
        switch state(of: day, counts: counts, today: today, start: start) {
        case .toFill, .open: true
        default: false
        }
    }

    /// `past`: distinct day numbers, oldest first. A stretch breaks where more than `maxBreak` empty days lie between
    /// two entry days. Returns the first day of the stretch with the most entry days (a tie goes to the later one).
    private static func automaticStart(_ past: [Int]) -> Int? {
        guard let first = past.first else { return nil }
        var best = (start: first, days: 0)
        var stretch = (start: first, days: 0)
        var previous = first
        for number in past {
            if number - previous - 1 > maxBreak {
                if stretch.days >= best.days { best = stretch }
                stretch = (number, 0)
            }
            stretch.days += 1
            previous = number
        }
        if stretch.days >= best.days { best = stretch }
        return best.start
    }
}
