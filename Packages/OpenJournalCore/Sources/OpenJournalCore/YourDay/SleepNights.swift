import Foundation

/// One stage of a sleep sample, as HealthKit reports it (the app maps its own values to these).
public enum SleepStage: Sendable, Equatable, Hashable {
    case inBed, awake, core, deep, rem, unspecified

    /// True for the stages that count as sleep. `inBed` and `awake` do not.
    public var isAsleep: Bool {
        switch self {
        case .core, .deep, .rem, .unspecified: true
        case .inBed, .awake: false
        }
    }
}

/// One sleep sample: a stage over a span of time. Several sources (iPhone, Watch, a sleep app) can write overlapping
/// samples for the same night.
public struct SleepSample: Sendable, Equatable {
    public var stage: SleepStage
    public var start: Date
    public var end: Date

    public init(stage: SleepStage, start: Date, end: Date) {
        self.stage = stage
        self.start = start
        self.end = end
    }
}

/// The sleep of one night. Every number counts each minute once, however many sources wrote it.
public struct SleepNight: Sendable, Equatable {
    /// Time asleep: the length of the union of all asleep samples.
    public var asleep: TimeInterval
    /// The start of the first asleep sample.
    public var bedtime: Date
    /// The end of the last asleep sample.
    public var wake: Date
    /// Stage totals. Nil when the night has no core, deep or REM sample at all (a phone without a Watch).
    public var deep: TimeInterval?
    public var rem: TimeInterval?
    public var core: TimeInterval?

    public init(
        asleep: TimeInterval, bedtime: Date, wake: Date,
        deep: TimeInterval? = nil, rem: TimeInterval? = nil, core: TimeInterval? = nil
    ) {
        self.asleep = asleep
        self.bedtime = bedtime
        self.wake = wake
        self.deep = deep
        self.rem = rem
        self.core = core
    }
}

public enum SleepNights {
    /// A night starts in the evening of the day before at this hour (local time) ...
    public static let eveningHour = 18
    /// ... and ends at noon of the day it is named for.
    public static let noonHour = 12

    /// The span of time whose sleep belongs to the night that ends on `day`: [day-1 18:00, day 12:00) in `timeZone`.
    /// Nil when `day` is not a "yyyy-MM-dd" day.
    public static func window(endingOn day: String, timeZone: TimeZone) -> DateInterval? {
        guard let end = CalendarDay(day) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        func moment(_ day: CalendarDay, hour: Int) -> Date? {
            calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: hour))
        }
        guard let from = moment(end.adding(days: -1), hour: eveningHour), let to = moment(end, hour: noonHour),
            from <= to
        else { return nil }
        return DateInterval(start: from, end: to)
    }

    /// The night in `samples` (already the samples of one night). Only asleep stages count. Nil when there is no
    /// asleep time.
    public static func night(_ samples: [SleepSample]) -> SleepNight? {
        let asleepSpans = merged(samples.filter { $0.stage.isAsleep })
        guard let first = asleepSpans.first, let last = asleepSpans.last else { return nil }
        let asleep = length(of: asleepSpans)
        guard asleep > 0 else { return nil }

        func total(_ stage: SleepStage) -> TimeInterval {
            length(of: merged(samples.filter { $0.stage == stage }))
        }
        let hasStages = samples.contains { $0.stage == .core || $0.stage == .deep || $0.stage == .rem }
        return SleepNight(
            asleep: asleep, bedtime: first.start, wake: last.end,
            deep: hasStages ? total(.deep) : nil,
            rem: hasStages ? total(.rem) : nil,
            core: hasStages ? total(.core) : nil)
    }

    /// The night that ends on `day`: the samples that start inside `window(endingOn:timeZone:)` (end excluded).
    public static func night(endingOn day: String, samples: [SleepSample], timeZone: TimeZone) -> SleepNight? {
        guard let window = window(endingOn: day, timeZone: timeZone) else { return nil }
        return night(samples.filter { $0.start >= window.start && $0.start < window.end })
    }

    /// The nights that end on each of `days`. A day with no night has no key.
    public static func nights(endingOn days: [String], samples: [SleepSample], timeZone: TimeZone) -> [String: SleepNight]
    {
        var result: [String: SleepNight] = [:]
        for day in days {
            if let night = night(endingOn: day, samples: samples, timeZone: timeZone) { result[day] = night }
        }
        return result
    }

    // MARK: Interval union

    /// Sorted, non-empty spans with overlapping or touching spans joined.
    private static func merged(_ samples: [SleepSample]) -> [(start: Date, end: Date)] {
        var result: [(start: Date, end: Date)] = []
        for sample in samples.filter({ $0.end > $0.start }).sorted(by: { $0.start < $1.start }) {
            if let last = result.last, sample.start <= last.end {
                result[result.count - 1].end = max(last.end, sample.end)
            } else {
                result.append((sample.start, sample.end))
            }
        }
        return result
    }

    private static func length(of spans: [(start: Date, end: Date)]) -> TimeInterval {
        spans.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }
    }
}
