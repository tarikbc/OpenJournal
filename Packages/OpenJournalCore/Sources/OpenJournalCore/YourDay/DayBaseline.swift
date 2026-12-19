import Foundation

/// How a value compares with the usual one.
public enum Trend: Sendable, Equatable {
    case lower, higher
}

/// The usual value of a person's sleep: the median of the days before. Without enough history there is no usual
/// value, so no trend. (The stress estimate has its own baselines: `StressModel`.)
public enum DayBaseline {
    /// How many days before the day count for the usual value.
    public static let days = 30
    /// The fewest days with data a usual value needs.
    public static let minimumDays = 7
    /// Sleep is "less/more than usual" from 30 minutes away.
    public static let sleepMargin: TimeInterval = 1800

    /// A margin that is hit exactly counts, whatever the floating point error.
    private static let tolerance = 1e-9

    /// The median of the finite values (the mean of the two middle ones for an even count). Nil for fewer than
    /// `minimumDays` finite values.
    public static func median(_ values: [Double]) -> Double? {
        let sorted = values.filter(\.isFinite).sorted()
        guard sorted.count >= minimumDays else { return nil }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    public static func sleepTrend(_ asleep: TimeInterval, history: [TimeInterval]) -> Trend? {
        guard asleep.isFinite, let usual = median(history) else { return nil }
        let difference = asleep - usual
        if difference <= -sleepMargin + tolerance { return .lower }
        if difference >= sleepMargin - tolerance { return .higher }
        return nil
    }

    /// The `count` days before `day`, newest first (day-1 ... day-count). Empty when `day` is not a day.
    public static func days(before day: String, count: Int) -> [String] {
        guard let start = CalendarDay(day), count > 0 else { return [] }
        return (1...count).map { start.adding(days: -$0).text }
    }
}
