/// A journal day (`Entry.day`, "yyyy-MM-dd") as a date on the Gregorian calendar, with no time and no time zone.
///
/// The calendar and the streaks count days with these values, never with clock times: a time zone or daylight saving
/// change does not move a day and does not change a count. All arithmetic is plain integer math on day numbers.
public struct CalendarDay: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let year: Int
    public let month: Int
    public let day: Int

    /// Reads "yyyy-MM-dd" only (four, two and two ASCII digits). Nil for anything else and for impossible dates such
    /// as "2026-02-31".
    public init?(_ text: String) {
        // A native string is contiguous UTF-8: no copy.
        let parts = text.utf8.withContiguousStorageIfAvailable(Self.parse)
            ?? Array(text.utf8).withUnsafeBufferPointer(Self.parse)
        guard let parts else { return nil }
        self.init(year: parts.year, month: parts.month, day: parts.day)
    }

    private static func parse(_ bytes: UnsafeBufferPointer<UInt8>) -> (year: Int, month: Int, day: Int)? {
        guard bytes.count == 10, bytes[4] == UInt8(ascii: "-"), bytes[7] == UInt8(ascii: "-") else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            var value = 0
            for index in range {
                let byte = bytes[index]
                guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
                value = value * 10 + Int(byte - UInt8(ascii: "0"))
            }
            return value
        }
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10) else { return nil }
        return (year, month, day)
    }

    /// Nil for an impossible date (month 13, 29 February in a common year, year 0).
    public init?(year: Int, month: Int, day: Int) {
        guard year >= 1, (1...12).contains(month), day >= 1, day <= Self.daysIn(month: month, year: year) else {
            return nil
        }
        self.init(checkedYear: year, month: month, day: day)
    }

    private init(checkedYear year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// "2026-12-18".
    public var text: String {
        Self.padded(year, 4) + "-" + Self.padded(month, 2) + "-" + Self.padded(day, 2)
    }

    public var description: String { text }

    /// The day `days` days later (earlier when negative).
    public func adding(days: Int) -> CalendarDay {
        Self(dayNumber: dayNumber + days)
    }

    /// The days from this day to `other`: positive when `other` is later.
    public func days(to other: CalendarDay) -> Int {
        other.dayNumber - dayNumber
    }

    /// 1 = Sunday … 7 = Saturday (the numbering of `Calendar.firstWeekday`).
    public var weekday: Int {
        // Day number 0, 1 January 1970, was a Thursday (5).
        ((dayNumber % 7) + 7 + 4) % 7 + 1
    }

    public static func < (lhs: CalendarDay, rhs: CalendarDay) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }

    // MARK: Day numbers

    /// Days since 1 January 1970 (negative before). The proleptic Gregorian calendar, after H. Hinnant's
    /// `days_from_civil`.
    var dayNumber: Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let monthFromMarch = (month + 9) % 12
        let dayOfYear = (153 * monthFromMarch + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    /// The day with day number `number` (`civil_from_days`).
    init(dayNumber number: Int) {
        let z = number + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthFromMarch = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthFromMarch + 2) / 5 + 1
        let month = monthFromMarch < 10 ? monthFromMarch + 3 : monthFromMarch - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        self.init(checkedYear: year, month: month, day: day)
    }

    static func isLeap(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
    }

    static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: isLeap(year) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    private static func padded(_ value: Int, _ width: Int) -> String {
        let digits = String(value)
        return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
    }
}

/// One month of the calendar as the grid shows it: empty cells up to the first weekday, then every day of the month.
public struct MonthGrid: Equatable, Sendable, Identifiable {
    public let year: Int
    public let month: Int
    /// `nil` for the empty cells before the 1st; no empty cells after the last day.
    public let cells: [CalendarDay?]

    /// "2026-12".
    public var id: String {
        CalendarDay(year: year, month: month, day: 1).map { String($0.text.prefix(7)) } ?? "\(year)-\(month)"
    }

    /// The months from the month of `from` through the month of `through`, oldest first, each in full. Weeks start on
    /// `firstWeekday` (1 = Sunday … 7 = Saturday; another value means Sunday). Empty when `from` is after `through`.
    public static func months(from: CalendarDay, through: CalendarDay, firstWeekday: Int) -> [MonthGrid] {
        guard from <= through else { return [] }
        let first = (1...7).contains(firstWeekday) ? firstWeekday : 1
        var result: [MonthGrid] = []
        var year = from.year
        var month = from.month
        while (year, month) <= (through.year, through.month) {
            guard let start = CalendarDay(year: year, month: month, day: 1) else { break }
            let leading = (start.weekday - first + 7) % 7
            var cells = [CalendarDay?](repeating: nil, count: leading)
            let length = CalendarDay.daysIn(month: month, year: year)
            cells.reserveCapacity(leading + length)
            for offset in 0..<length { cells.append(start.adding(days: offset)) }
            result.append(MonthGrid(year: year, month: month, cells: cells))
            month += 1
            if month > 12 {
                month = 1
                year += 1
            }
        }
        return result
    }
}
