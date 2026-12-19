import Foundation
import OpenJournalCore

/// What Apple Health knows about one journal day. Read only, and only in memory: nothing here is stored.
struct HealthDay: Sendable, Equatable {
    var sleep: SleepFact?
    var heart: HeartFact?
    /// The day's State of Mind: its last daily mood, else its last momentary emotion.
    var mood: MoodCheckIn?
    var movement: MovementFact?
    /// The day's workouts, by start.
    var workouts: [WorkoutFact] = []
    /// The workouts of the seven journal days that end on the day (at least the day's own).
    var weekWorkouts = 0

    /// No sleep, heart, mood, movement or workout: the card shows one line instead.
    var isEmpty: Bool {
        sleep == nil && heart == nil && mood == nil && movement == nil && workouts.isEmpty
    }
}

/// Reads a journal day (05:00 to 05:00) from Health and builds its facts. Each part (sleep, heart, mood, movement,
/// workouts) is read on its own: a part that fails is missing, the others stay.
enum HealthDayLoader {
    static func load(day: String, reader: any HealthReading, timeZone: TimeZone) async -> HealthDay {
        async let sleep = sleepFact(day: day, reader: reader, timeZone: timeZone)
        async let heart = heartFact(day: day, reader: reader, timeZone: timeZone)
        async let mood = moodFact(day: day, reader: reader, timeZone: timeZone)
        async let movement = movementFact(day: day, reader: reader, timeZone: timeZone)
        async let workouts = workoutFacts(day: day, reader: reader, timeZone: timeZone)
        let (dayWorkouts, weekWorkouts) = await workouts
        return HealthDay(
            sleep: await sleep, heart: await heart, mood: await mood, movement: await movement, workouts: dayWorkouts,
            weekWorkouts: weekWorkouts)
    }

    /// The first day of the usual values: `DayBaseline.days` days before `day`.
    private static func firstHistoryDay(before day: String) -> String? {
        CalendarDay(day)?.adding(days: -DayBaseline.days).text
    }

    /// The night that ends on `day`, compared with the nights of the 30 days before. One read covers them all.
    private static func sleepFact(day: String, reader: any HealthReading, timeZone: TimeZone) async -> SleepFact? {
        guard let firstDay = firstHistoryDay(before: day),
            let first = SleepNights.window(endingOn: firstDay, timeZone: timeZone),
            let last = SleepNights.window(endingOn: day, timeZone: timeZone)
        else { return nil }
        do {
            let samples = try await reader.sleepSamples(in: DateInterval(start: first.start, end: last.end))
            guard let night = SleepNights.night(endingOn: day, samples: samples, timeZone: timeZone) else { return nil }
            let history = SleepNights.nights(
                endingOn: DayBaseline.days(before: day, count: DayBaseline.days), samples: samples, timeZone: timeZone)
            return SleepFact(
                night: night, trend: DayBaseline.sleepTrend(night.asleep, history: history.values.map(\.asleep)))
        } catch {
            return nil
        }
    }

    /// The day's HRV and resting heart rate, each compared with the 30 days before. Nil when both are missing. HRV
    /// counts by journal day (from 05:00); resting heart rate by calendar day (from 00:00), because the Watch writes
    /// one resting sample per calendar day just after midnight, which a 05:00 day would give to the day before.
    private static func heartFact(day: String, reader: any HealthReading, timeZone: TimeZone) async -> HeartFact? {
        guard let firstDay = firstHistoryDay(before: day),
            let journalStart = DayWindows.journalDay(firstDay, timeZone: timeZone)?.start,
            let calendarStart = DayWindows.calendarDay(firstDay, timeZone: timeZone)?.start
        else { return nil }
        async let hrv = averages(.hrv, day: day, from: journalStart, reader: reader, timeZone: timeZone)
        async let resting = averages(.resting, day: day, from: calendarStart, reader: reader, timeZone: timeZone)
        let (hrvDay, restingDay) = await (hrv, resting)
        guard hrvDay.value != nil || restingDay.value != nil else { return nil }
        return HeartFact(
            hrv: hrvDay.value, hrvTrend: hrvDay.value.flatMap { DayBaseline.hrvTrend($0, history: hrvDay.history) },
            resting: restingDay.value,
            restingTrend: restingDay.value.flatMap { DayBaseline.restingTrend($0, history: restingDay.history) })
    }

    /// `metric` on `day`, and its values on the 30 days before. Nothing when the read fails.
    private static func averages(
        _ metric: HeartMetric, day: String, from start: Date, reader: any HealthReading, timeZone: TimeZone
    ) async -> (value: Double?, history: [Double]) {
        do {
            let averages = try await reader.dailyAverages(
                metric, from: start, days: DayBaseline.days + 1, timeZone: timeZone)
            return (averages[day], DayBaseline.days(before: day, count: DayBaseline.days).compactMap { averages[$0] })
        } catch {
            return (nil, [])
        }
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
