import Foundation
import OpenJournalCore

/// What Apple Health knows about one journal day. Read only, and only in memory: nothing here is stored.
struct HealthDay: Sendable, Equatable {
    var sleep: SleepFact?
    /// The day's stress estimate against its own 30 days before. An estimate for a journal, not a medical value.
    var stress: StressEstimate?
    /// The day's State of Mind: its last daily mood, else its last momentary emotion.
    var mood: MoodCheckIn?
    var movement: MovementFact?
    /// The day's workouts, by start.
    var workouts: [WorkoutFact] = []
    /// The workouts of the seven journal days that end on the day (at least the day's own).
    var weekWorkouts = 0

    /// No sleep, stress level, mood, movement or workout: the card shows one line instead. A stress estimate without
    /// a level does not count.
    var isEmpty: Bool {
        sleep == nil && !hasStressLevel && mood == nil && movement == nil && workouts.isEmpty
    }

    private var hasStressLevel: Bool {
        if case .level? = stress { return true }
        return false
    }
}

/// Reads a journal day (05:00 to 05:00) from Health and builds its facts. Each part (sleep and stress, mood, movement,
/// workouts) is read on its own, and so is each input of the stress estimate: a part that fails is missing, the others
/// stay.
enum HealthDayLoader {
    static func load(day: String, reader: any HealthReading, timeZone: TimeZone) async -> HealthDay {
        async let body = sleepAndStress(day: day, reader: reader, timeZone: timeZone)
        async let mood = moodFact(day: day, reader: reader, timeZone: timeZone)
        async let movement = movementFact(day: day, reader: reader, timeZone: timeZone)
        async let workouts = workoutFacts(day: day, reader: reader, timeZone: timeZone)
        let (sleep, stress) = await body
        let (dayWorkouts, weekWorkouts) = await workouts
        return HealthDay(
            sleep: sleep, stress: stress, mood: await mood, movement: await movement, workouts: dayWorkouts,
            weekWorkouts: weekWorkouts)
    }

    /// The first day of the usual values: `DayBaseline.days` days before `day`.
    private static func firstHistoryDay(before day: String) -> String? {
        CalendarDay(day)?.adding(days: -DayBaseline.days).text
    }

    /// The night that ends on `day` compared with the nights of the 30 days before, and the day's stress estimate
    /// against the same 30 days. Each input is read once for all 31 days, at the same time: the sleep samples, the
    /// resting heart rate by calendar day, and the HRV, wrist temperature and breathing rate samples over [the night
    /// window of the first day, the end of the journal day). HRV comes from one mode for all 31 days
    /// (`StressModel.hrvPerDay`): the nights while asleep, or the journal days while awake. A read that fails leaves
    /// its input empty: without sleep, HRV counts over the journal day; without HRV there is no level.
    private static func sleepAndStress(day: String, reader: any HealthReading, timeZone: TimeZone) async
        -> (sleep: SleepFact?, stress: StressEstimate?)
    {
        guard let firstDay = firstHistoryDay(before: day),
            let first = SleepNights.window(endingOn: firstDay, timeZone: timeZone),
            let last = SleepNights.window(endingOn: day, timeZone: timeZone),
            let journalDay = DayWindows.journalDay(day, timeZone: timeZone),
            let restingStart = DayWindows.calendarDay(firstDay, timeZone: timeZone)?.start
        else { return (nil, nil) }
        let span = DateInterval(start: first.start, end: journalDay.end)
        async let sleepRead = try? reader.sleepSamples(in: DateInterval(start: first.start, end: last.end))
        async let resting = try? reader.dailyAverages(
            .resting, from: restingStart, days: DayBaseline.days + 1, timeZone: timeZone)
        async let hrv = samples(.hrv, in: span, reader: reader)
        async let temperature = samples(.wristTemperature, in: span, reader: reader)
        async let breathing = samples(.breathing, in: span, reader: reader)

        let history = DayBaseline.days(before: day, count: DayBaseline.days)
        let days = [day] + history
        let nights = await sleepRead.map { SleepNights.nights(endingOn: days, samples: $0, timeZone: timeZone) } ?? [:]
        let inputs = await StressInputs(
            hrv: StressModel.hrvPerDay(samples: hrv, nights: nights, day: day, timeZone: timeZone),
            resting: resting ?? [:], asleep: nights.mapValues(\.asleep),
            wristTemperature: StressModel.nightMeans(samples: temperature, days: days, timeZone: timeZone),
            breathing: StressModel.nightMeans(samples: breathing, days: days, timeZone: timeZone))
        let sleep = nights[day].map { night in
            SleepFact(
                night: night,
                trend: DayBaseline.sleepTrend(night.asleep, history: history.compactMap { nights[$0]?.asleep }))
        }
        return (sleep, StressModel.estimate(day: day, inputs: inputs))
    }

    /// The samples of `metric` in `interval`, as the estimate takes them. None when the read fails.
    private static func samples(_ metric: SampleMetric, in interval: DateInterval, reader: any HealthReading) async
        -> [(Date, Double)]
    {
        let read = (try? await reader.samples(metric, in: interval)) ?? []
        return read.map { ($0.date, $0.value) }
    }

    /// The State of Mind of the journal day (05:00 to 05:00). Nil when the read fails.
    private static func moodFact(day: String, reader: any HealthReading, timeZone: TimeZone) async -> MoodCheckIn? {
        guard let interval = DayWindows.journalDay(day, timeZone: timeZone) else { return nil }
        return try? await reader.stateOfMind(in: interval)
    }

    /// The day's steps, exercise minutes and daylight minutes, rounded. A total of 0 is missing; nil when all are.
    private static func movementFact(day: String, reader: any HealthReading, timeZone: TimeZone) async
        -> MovementFact?
    {
        guard let interval = DayWindows.journalDay(day, timeZone: timeZone) else { return nil }
        async let steps = count(.steps, in: interval, reader: reader)
        async let exercise = count(.exerciseMinutes, in: interval, reader: reader)
        async let daylight = count(.daylightMinutes, in: interval, reader: reader)
        let fact = await MovementFact(steps: steps, exerciseMinutes: exercise, daylightMinutes: daylight)
        return fact == MovementFact() ? nil : fact
    }

    private static func count(_ metric: MovementMetric, in interval: DateInterval, reader: any HealthReading) async
        -> Int?
    {
        do {
            guard let total = try await reader.total(metric, in: interval),
                let rounded = Int(exactly: total.rounded()), rounded > 0
            else { return nil }
            return rounded
        } catch {
            return nil
        }
    }

    /// The day's workouts by start, and how many workouts its week has: never fewer than the day's (a failed week read
    /// counts the day's only).
    private static func workoutFacts(day: String, reader: any HealthReading, timeZone: TimeZone) async
        -> (day: [WorkoutFact], week: Int)
    {
        guard let dayInterval = DayWindows.journalDay(day, timeZone: timeZone),
            let weekInterval = DayWindows.week(endingOn: day, timeZone: timeZone)
        else { return ([], 0) }
        async let dayList = try? reader.workouts(in: dayInterval)
        async let weekList = try? reader.workouts(in: weekInterval)
        let workouts = (await dayList ?? []).sorted { $0.start < $1.start }
        return (workouts, max(await weekList?.count ?? 0, workouts.count))
    }
}
