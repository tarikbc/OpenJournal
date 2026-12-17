import Foundation

/// A calendar day (`yyyy-MM-dd`) and the UTC range that is sure to hold every photo taken on that local day.
public struct DayWindow: Sendable, Hashable {
    public enum Invalid: Error, Equatable { case day(String) }

    public let day: String
    private let start: Date

    private static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    public init(day: String) throws {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        guard day.count == 10, parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
            let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
            let date = Self.calendar.date(from: DateComponents(year: y, month: m, day: d)),
            Self.calendar.dateComponents([.year, .month, .day], from: date) == DateComponents(year: y, month: m, day: d)
        else { throw Invalid.day(day) }
        self.day = day
        self.start = date
    }

    /// [day 00:00 UTC - 14 h, next day 00:00 UTC + 12 h). Covers every zone from UTC-12 to UTC+14.
    public var utcQueryRange: (gte: Date, lt: Date) {
        let nextDay = Self.calendar.date(byAdding: .day, value: 1, to: start)!
        return (start.addingTimeInterval(-14 * 3600), nextDay.addingTimeInterval(12 * 3600))
    }

    /// Immich writes local wall time with a literal `Z`, so only the date part counts.
    public func contains(localDateTime: String) -> Bool {
        localDateTime.prefix(10) == day
    }
}
