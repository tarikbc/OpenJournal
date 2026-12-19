import Foundation

/// The night that ends on the day, and whether it was shorter or longer than usual.
public struct SleepFact: Sendable, Equatable {
    public var night: SleepNight
    public var trend: Trend?

    public init(night: SleepNight, trend: Trend? = nil) {
        self.night = night
        self.trend = trend
    }
}

/// The day's heart numbers: HRV (ms) and resting heart rate (bpm), each with its trend against the usual.
public struct HeartFact: Sendable, Equatable {
    public var hrv: Double?
    public var hrvTrend: Trend?
    public var resting: Double?
    public var restingTrend: Trend?

    public init(hrv: Double? = nil, hrvTrend: Trend? = nil, resting: Double? = nil, restingTrend: Trend? = nil) {
        self.hrv = hrv
        self.hrvTrend = hrvTrend
        self.resting = resting
        self.restingTrend = restingTrend
    }
}

/// The day's movement totals.
public struct MovementFact: Sendable, Equatable {
    public var steps: Int?
    public var exerciseMinutes: Int?
    public var daylightMinutes: Int?

    public init(steps: Int? = nil, exerciseMinutes: Int? = nil, daylightMinutes: Int? = nil) {
        self.steps = steps
        self.exerciseMinutes = exerciseMinutes
        self.daylightMinutes = daylightMinutes
    }
}

public struct WorkoutFact: Sendable, Equatable, Identifiable {
    public var id: String
    /// "Running".
    public var name: String
    /// How a prompt calls it: "run".
    public var noun: String
    public var start: Date
    public var duration: TimeInterval
    /// In meters.
    public var distance: Double?

    public init(
        id: String, name: String, noun: String, start: Date, duration: TimeInterval, distance: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.noun = noun
        self.start = start
        self.duration = duration
        self.distance = distance
    }
}

public struct EventFact: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool

    public init(id: String, title: String, start: Date, end: Date, isAllDay: Bool) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
    }
}

/// Everything the "Your day" card knows about one journal day. Read only; nothing here is stored.
public struct DayFacts: Sendable, Equatable {
    public var day: String
    public var sleep: SleepFact?
    public var heart: HeartFact?
    /// The day's State of Mind from Apple Health (`.dailyMood`, else the last `.momentaryEmotion`).
    public var mood: MoodCheckIn?
    public var movement: MovementFact?
    public var workouts: [WorkoutFact]
    /// The workouts of the seven journal days that end on `day`.
    public var weekWorkouts: Int
    public var events: [EventFact]

    public init(
        day: String, sleep: SleepFact? = nil, heart: HeartFact? = nil, mood: MoodCheckIn? = nil,
        movement: MovementFact? = nil, workouts: [WorkoutFact] = [], weekWorkouts: Int = 0, events: [EventFact] = []
    ) {
        self.day = day
        self.sleep = sleep
        self.heart = heart
        self.mood = mood
        self.movement = movement
        self.workouts = workouts
        self.weekWorkouts = weekWorkouts
        self.events = events
    }
}

/// The time spans the card reads for a journal day (05:00 to 05:00, like `EntryDay`).
public enum DayWindows {
    public static let dayStartHour = 5

    /// [day 05:00, day+1 05:00) in `timeZone`. Nil when `day` is not a "yyyy-MM-dd" day.
    public static func journalDay(_ day: String, timeZone: TimeZone) -> DateInterval? {
        interval(from: day, offset: 0, hour: dayStartHour, timeZone: timeZone)
    }

    /// [day 00:00, day+1 00:00) in `timeZone`: the calendar day, for a value Health keeps per calendar day (resting
    /// heart rate). Nil when `day` is not a "yyyy-MM-dd" day.
    public static func calendarDay(_ day: String, timeZone: TimeZone) -> DateInterval? {
        interval(from: day, offset: 0, hour: 0, timeZone: timeZone)
    }

    /// [day-6 05:00, day+1 05:00): seven journal days that end with `day`.
    public static func week(endingOn day: String, timeZone: TimeZone) -> DateInterval? {
        interval(from: day, offset: -6, hour: dayStartHour, timeZone: timeZone)
    }

    private static func interval(from day: String, offset: Int, hour: Int, timeZone: TimeZone) -> DateInterval? {
        guard let last = CalendarDay(day) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        func moment(_ day: CalendarDay) -> Date? {
            calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: hour))
        }
        guard let start = moment(last.adding(days: offset)), let end = moment(last.adding(days: 1)), start <= end
        else { return nil }
        return DateInterval(start: start, end: end)
    }
}
