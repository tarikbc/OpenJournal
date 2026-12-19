import Foundation
import HealthKit
import OpenJournalCore
import Synchronization
import Testing
@testable import OpenJournal

/// The Health part of the "Your day" card: the loader asks Health for the journal day's windows (05:00 to 05:00, the
/// night that ends that morning, 30 days of usual values) and builds the day's facts; a part that fails leaves the
/// others. Every test uses `FakeHealth`: never the iPhone's Health data.
struct HealthDayLoaderTests {
    private static let zone = TimeZone(identifier: "America/Sao_Paulo")!
    private static let day = "2026-12-19"

    /// `hour:minute` on `day` `month` 2026 on the São Paulo clock.
    private static func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let date = calendar.date(
            from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))
        else { preconditionFailure("not a time") }
        return date
    }

    /// Answers from fixed data and records the arguments of every call.
    private final class FakeHealth: HealthReading {
        struct Calls {
            var sleep: [DateInterval] = []
            var averages: [(metric: HeartMetric, start: Date, days: Int, timeZone: TimeZone)] = []
            var totals: [(metric: MovementMetric, interval: DateInterval)] = []
            var workouts: [DateInterval] = []
        }

        struct Failure: Error {}

        /// Nil: `sleepSamples` throws.
        private let sleep: [SleepSample]?
        private let averages: [HeartMetric: [String: Double]]
        private let totals: [MovementMetric: Double]
        private let workoutList: [WorkoutFact]
        private let calls = Mutex(Calls())

        init(
            sleep: [SleepSample]? = [], averages: [HeartMetric: [String: Double]] = [:],
            totals: [MovementMetric: Double] = [:], workouts: [WorkoutFact] = []
        ) {
            self.sleep = sleep
            self.averages = averages
            self.totals = totals
            self.workoutList = workouts
        }

        var recorded: Calls { calls.withLock { $0 } }

        var isAvailable: Bool { true }

        func needsRequest() async -> Bool { false }

        func requestAccess() async {}

        func sleepSamples(in interval: DateInterval) async throws -> [SleepSample] {
            calls.withLock { $0.sleep.append(interval) }
            guard let sleep else { throw Failure() }
            return sleep.filter { $0.end > interval.start && $0.start < interval.end }
        }

        func dailyAverages(_ metric: HeartMetric, from start: Date, days: Int, timeZone: TimeZone) async throws
            -> [String: Double]
        {
            calls.withLock { $0.averages.append((metric, start, days, timeZone)) }
            return averages[metric] ?? [:]
        }

        func total(_ metric: MovementMetric, in interval: DateInterval) async throws -> Double? {
            calls.withLock { $0.totals.append((metric, interval)) }
            return totals[metric]
        }

        func workouts(in interval: DateInterval) async throws -> [WorkoutFact] {
            calls.withLock { $0.workouts.append(interval) }
            return workoutList.filter { $0.start >= interval.start && $0.start < interval.end }
        }
    }

    /// Ten nights of 8 h (23:00 to 07:00) that end on 9 to 18 December, and the day's night: 6 h 5 min from 23:55.
    private static var nights: [SleepSample] {
        (9...18).map { SleepSample(stage: .core, start: at(12, $0 - 1, 23), end: at(12, $0, 7)) }
            + [SleepSample(stage: .core, start: at(12, 18, 23, 55), end: at(12, 19, 6))]
    }

    /// `usual` on the ten days 9 to 18 December, and `value` on the day.
    private static func averages(usual: Double, day value: Double) -> [String: Double] {
        var result = [day: value]
        for dayOfMonth in 9...18 { result[String(format: "2026-12-%02d", dayOfMonth)] = usual }
        return result
    }

    private static func run(_ id: String, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> WorkoutFact {
        WorkoutFact(
            id: id, name: "Running", noun: "run", start: at(month, day, hour, minute), duration: 1800, distance: 5000)
    }

    /// One run on the day, two more in its week (one at 00:30 on 19 December: the 18th's journal day), and one at 04:30
    /// on 13 December: the 12th's journal day, before the week.
    private static let runs = [
        run("before-week", 12, 13, 4, 30), run("week", 12, 14, 7), run("after-midnight", 12, 19, 0, 30),
        run("day", 12, 19, 18),
    ]

    @Test func loaderAsksJournalDayWindows() async {
        let health = FakeHealth()
        _ = await HealthDayLoader.load(day: Self.day, reader: health, timeZone: Self.zone)
        let calls = health.recorded

        #expect(calls.sleep == [DateInterval(start: Self.at(11, 18, 18), end: Self.at(12, 19, 12))])

        #expect(calls.averages.count == 2)
        #expect(Set(calls.averages.map(\.metric)) == [.hrv, .resting])
        for call in calls.averages {
            #expect(call.start == Self.at(11, 19, 5))
            #expect(call.days == 31)
            #expect(call.timeZone == Self.zone)
        }

        let journalDay = DateInterval(start: Self.at(12, 19, 5), end: Self.at(12, 20, 5))
        #expect(calls.totals.count == 3)
        #expect(Set(calls.totals.map(\.metric)) == [.steps, .exerciseMinutes, .daylightMinutes])
        #expect(calls.totals.allSatisfy { $0.interval == journalDay })

        let week = DateInterval(start: Self.at(12, 13, 5), end: Self.at(12, 20, 5))
        #expect(calls.workouts.sorted { $0.duration < $1.duration } == [journalDay, week])
    }

    @Test func loaderBuildsFacts() async {
        let health = FakeHealth(
            sleep: Self.nights,
            averages: [.hrv: Self.averages(usual: 50, day: 40), .resting: Self.averages(usual: 60, day: 58)],
            totals: [.steps: 9120.4, .exerciseMinutes: 41.6, .daylightMinutes: 0],
            workouts: Self.runs)

        let day = await HealthDayLoader.load(day: Self.day, reader: health, timeZone: Self.zone)

        #expect(day.sleep?.night.asleep == 21900)
        #expect(day.sleep?.trend == .lower)
        #expect(day.heart?.hrv == 40)
        #expect(day.heart?.hrvTrend == .lower)
        #expect(day.heart?.resting == 58)
        #expect(day.heart?.restingTrend == nil)
        #expect(day.movement == MovementFact(steps: 9120, exerciseMinutes: 42, daylightMinutes: nil))
        #expect(day.workouts.map(\.id) == ["day"])
        #expect(day.weekWorkouts == 3)
        #expect(!day.isEmpty)
    }

    @Test func failingPartLeavesOthers() async {
        let health = FakeHealth(
            sleep: nil,
            averages: [.hrv: Self.averages(usual: 50, day: 40), .resting: Self.averages(usual: 60, day: 58)],
            totals: [.steps: 9120.4, .exerciseMinutes: 41.6, .daylightMinutes: 12],
            workouts: [Self.run("late", 12, 19, 18), Self.run("early", 12, 19, 7)])

        let day = await HealthDayLoader.load(day: Self.day, reader: health, timeZone: Self.zone)

        #expect(day.sleep == nil)
        #expect(day.heart == HeartFact(hrv: 40, hrvTrend: .lower, resting: 58, restingTrend: nil))
        #expect(day.movement == MovementFact(steps: 9120, exerciseMinutes: 42, daylightMinutes: 12))
        #expect(day.workouts.map(\.id) == ["early", "late"])
        #expect(day.weekWorkouts == 2)
        #expect(!day.isEmpty)
    }

    @Test func emptyHealthIsEmpty() async {
        let day = await HealthDayLoader.load(day: Self.day, reader: FakeHealth(), timeZone: Self.zone)

        #expect(day.isEmpty)
        #expect(day == HealthDay(sleep: nil, heart: nil, movement: nil, workouts: [], weekWorkouts: 0))
        #expect(day.sleep?.trend == nil)
        #expect(day.heart?.hrvTrend == nil)
        #expect(day.heart?.restingTrend == nil)
    }

    @Test func workoutNames() {
        #expect(WorkoutNames.names(.running) == ("Running", "run"))
        #expect(WorkoutNames.names(.traditionalStrengthTraining) == ("Strength training", "workout"))
        #expect(WorkoutNames.names(.archery) == ("Workout", "workout"))
    }

    @Test func dayStartMatchesEntryDay() {
        #expect(DayWindows.dayStartHour == EntryDay.dayEndsAtHour)
    }
}
