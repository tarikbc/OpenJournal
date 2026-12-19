import Foundation
import HealthKit
import OpenJournalCore
import Synchronization
import Testing
@testable import OpenJournal

/// The Health part of the "Your day" card: the loader asks Health for the journal day's windows (05:00 to 05:00, the
/// night that ends that morning, 30 days of usual values; resting heart rate by calendar day) and builds the day's
/// facts and its stress estimate; a part that fails leaves the others. Every test uses `FakeHealth`: never the iPhone's
/// Health data.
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
            var moods: [DateInterval] = []
            var samples: [(metric: SampleMetric, interval: DateInterval)] = []
        }

        struct Failure: Error {}

        /// Nil: `sleepSamples` throws.
        private let sleep: [SleepSample]?
        private let averages: [HeartMetric: [String: Double]]
        private let totals: [MovementMetric: Double]
        private let workoutList: [WorkoutFact]
        /// True: a workout read longer than one day (the week's) throws.
        private let failsWeekWorkouts: Bool
        private let mood: MoodCheckIn?
        /// True: `stateOfMind` throws.
        private let failsMood: Bool
        private let sampleList: [SampleMetric: [(date: Date, value: Double)]]
        /// The metrics whose `samples` read throws.
        private let failsSamples: Set<SampleMetric>
        private let calls = Mutex(Calls())

        init(
            sleep: [SleepSample]? = [], averages: [HeartMetric: [String: Double]] = [:],
            totals: [MovementMetric: Double] = [:], workouts: [WorkoutFact] = [], failsWeekWorkouts: Bool = false,
            mood: MoodCheckIn? = nil, failsMood: Bool = false,
            samples: [SampleMetric: [(date: Date, value: Double)]] = [:], failsSamples: Set<SampleMetric> = []
        ) {
            self.sleep = sleep
            self.averages = averages
            self.totals = totals
            self.workoutList = workouts
            self.failsWeekWorkouts = failsWeekWorkouts
            self.mood = mood
            self.failsMood = failsMood
            sampleList = samples
            self.failsSamples = failsSamples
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
            if failsWeekWorkouts, interval.duration > 2 * 86_400 { throw Failure() }
            return workoutList.filter { $0.start >= interval.start && $0.start < interval.end }
        }

        func stateOfMind(in interval: DateInterval) async throws -> MoodCheckIn? {
            calls.withLock { $0.moods.append(interval) }
            if failsMood { throw Failure() }
            return mood
        }

        /// The samples whose date is inside `interval`.
        func samples(_ metric: SampleMetric, in interval: DateInterval) async throws -> [(date: Date, value: Double)] {
            calls.withLock { $0.samples.append((metric, interval)) }
            if failsSamples.contains(metric) { throw Failure() }
            return (sampleList[metric] ?? []).filter { interval.start <= $0.date && $0.date < interval.end }
        }
    }

    /// `hour:minute` `offset` days from `day` `month` 2026 on the São Paulo clock.
    private static func at(_ month: Int, _ day: Int, plus offset: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let date = calendar.date(byAdding: .day, value: offset, to: at(month, day, hour, minute)) else {
            preconditionFailure("not a time")
        }
        return date
    }

    /// The stress samples of `loaderBuildsStressInputs`. HRV on the 20 days before (29 November to 18 December): 50
    /// ms at 03:00, during each night's sleep, and 30 ms at 15:00; on the day 40 and 44 ms during its night's sleep
    /// (03:00, 04:00) and 80 ms at 15:00. Wrist temperature and breathing rate: 35.0 °C and 14 per minute at 02:00 on
    /// 9 to 18 December, 35.5 °C and 16 per minute at 02:00 on the day.
    private static var stressSamples: [SampleMetric: [(date: Date, value: Double)]] {
        let hrvHistory = (1...20).flatMap {
            [(date: at(12, 19, plus: -$0, 3), value: 50.0), (date: at(12, 19, plus: -$0, 15), value: 30.0)]
        }
        let hrvDay = [
            (date: at(12, 19, 3), value: 40.0), (date: at(12, 19, 4), value: 44.0), (date: at(12, 19, 15), value: 80.0),
        ]
        let nights = 9...18
        return [
            .hrv: hrvHistory + hrvDay,
            .wristTemperature: nights.map { (date: at(12, $0, 2), value: 35.0) }
                + [(date: at(12, 19, 2), value: 35.5)],
            .breathing: nights.map { (date: at(12, $0, 2), value: 14.0) } + [(date: at(12, 19, 2), value: 16.0)],
        ]
    }

    /// Twenty nights of 8 h (23:00 to 07:00) that end on 29 November to 18 December, and the day's night: 6 h 5 min
    /// from 23:55.
    private static var nights: [SleepSample] {
        (1...20).map { SleepSample(stage: .core, start: at(12, 19, plus: -$0 - 1, 23), end: at(12, 19, plus: -$0, 7)) }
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

        // Resting heart rate by calendar day, from 00:00 30 days before: the Watch writes one sample per calendar day,
        // just after midnight, which a 05:00 day would give to the day before. HRV comes from its samples.
        #expect(calls.averages.count == 1)
        #expect(calls.averages.first?.metric == .resting)
        #expect(calls.averages.first?.start == Self.at(11, 19, 0))
        #expect(calls.averages.first?.days == 31)
        #expect(calls.averages.first?.timeZone == Self.zone)

        let journalDay = DateInterval(start: Self.at(12, 19, 5), end: Self.at(12, 20, 5))
        #expect(calls.totals.count == 3)
        #expect(Set(calls.totals.map(\.metric)) == [.steps, .exerciseMinutes, .daylightMinutes])
        #expect(calls.totals.allSatisfy { $0.interval == journalDay })

        let week = DateInterval(start: Self.at(12, 13, 5), end: Self.at(12, 20, 5))
        #expect(calls.workouts.sorted { $0.duration < $1.duration } == [journalDay, week])
    }

    @Test func loaderBuildsFacts() async {
        let health = FakeHealth(
            sleep: Self.nights, averages: [.resting: Self.averages(usual: 60, day: 58)],
            totals: [.steps: 9120.4, .exerciseMinutes: 41.6, .daylightMinutes: 0],
            workouts: Self.runs)

        let day = await HealthDayLoader.load(day: Self.day, reader: health, timeZone: Self.zone)

        #expect(day.sleep?.night.asleep == 21900)
        #expect(day.sleep?.trend == .lower)
        // No HRV: no level.
        #expect(day.stress == .notEnoughData(hrvDays: 0))
        #expect(day.movement == MovementFact(steps: 9120, exerciseMinutes: 42, daylightMinutes: nil))
        #expect(day.workouts.map(\.id) == ["day"])
        #expect(day.weekWorkouts == 3)
        #expect(!day.isEmpty)
    }

    @Test func failingPartLeavesOthers() async {
        let health = FakeHealth(
            sleep: nil, averages: [.resting: Self.averages(usual: 60, day: 58)],
            totals: [.steps: 9120.4, .exerciseMinutes: 41.6, .daylightMinutes: 12],
            workouts: [Self.run("late", 12, 19, 18), Self.run("early", 12, 19, 7)], samples: Self.stressSamples)

        let day = await HealthDayLoader.load(day: Self.day, reader: health, timeZone: Self.zone)

        #expect(day.sleep == nil)
        guard case .level(_, let factors, _, _)? = day.stress else {
            Issue.record("no level: \(String(describing: day.stress))")
            return
        }
        #expect(factors.map(\.kind) == [.hrv, .resting, .wristTemperature, .breathing])
        #expect(day.movement == MovementFact(steps: 9120, exerciseMinutes: 42, daylightMinutes: 12))
        #expect(day.workouts.map(\.id) == ["early", "late"])
        #expect(day.weekWorkouts == 2)
        #expect(!day.isEmpty)
    }

    /// A failed week read never counts fewer workouts than the day has.
    @Test func failedWeekReadKeepsTheDaysWorkouts() async {
        let health = FakeHealth(
            workouts: [Self.run("late", 12, 19, 18), Self.run("early", 12, 19, 7), Self.run("week", 12, 14, 7)],
            failsWeekWorkouts: true)

        let day = await HealthDayLoader.load(day: Self.day, reader: health, timeZone: Self.zone)

        #expect(day.workouts.map(\.id) == ["early", "late"])
        #expect(day.weekWorkouts == 2)
    }

    /// A Health statistics bucket counts for the day of its middle: resting heart rate for the calendar day, HRV for
    /// the journal day. A daylight saving change that moves a bucket's ends by an hour does not move its day.
    @Test func averageBucketsKeyByTheirMiddle() throws {
        #expect(
            HealthKitReader.dayKey(.resting, start: Self.at(12, 19, 0), end: Self.at(12, 20, 0), timeZone: Self.zone)
                == "2026-12-19")
        #expect(
            HealthKitReader.dayKey(.hrv, start: Self.at(12, 19, 5), end: Self.at(12, 20, 5), timeZone: Self.zone)
                == "2026-12-19")

        // New York leaves daylight saving time at 02:00 on 1 November 2026: that day lasts 25 hours. Buckets of 24
        // hours then start an hour early: at 04:00 instead of 05:00 (HRV), at 23:00 the day before instead of 00:00
        // (resting heart rate). Their start would give the day before; their middle gives the right day.
        let york = try #require(TimeZone(identifier: "America/New_York"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = york
        func nyc(_ day: Int, _ hour: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour)))
        }
        #expect(
            HealthKitReader.dayKey(.hrv, start: try nyc(2, 4), end: try nyc(3, 4), timeZone: york) == "2026-11-02")
        #expect(
            HealthKitReader.dayKey(.resting, start: try nyc(1, 23), end: try nyc(2, 23), timeZone: york)
                == "2026-11-02")
    }

    /// Health's "no data" error is no total, not a failure.
    @Test func noDataErrorIsNoTotal() {
        #expect(HealthKitReader.isNoData(HKError(.errorNoData)))
        #expect(!HealthKitReader.isNoData(HKError(.errorAuthorizationDenied)))
        #expect(!HealthKitReader.isNoData(FakeHealth.Failure()))
    }

    /// The day's State of Mind is read over the journal day (05:00 to 05:00). A day with only a mood is not empty; a
    /// failed mood read leaves the other parts.
    @Test func loaderReadsTheDaysMood() async {
        let mood = MoodCheckIn(valence: .pleasant, labels: [.calm], associations: [.work])
        let health = FakeHealth(mood: mood)

        let day = await HealthDayLoader.load(day: Self.day, reader: health, timeZone: Self.zone)

        #expect(health.recorded.moods == [DateInterval(start: Self.at(12, 19, 5), end: Self.at(12, 20, 5))])
        #expect(day.mood == mood)
        #expect(!day.isEmpty)

        let failing = FakeHealth(totals: [.steps: 9120], workouts: [Self.run("day", 12, 19, 18)], failsMood: true)
        let rest = await HealthDayLoader.load(day: Self.day, reader: failing, timeZone: Self.zone)

        #expect(failing.recorded.moods.count == 1)
        #expect(rest.mood == nil)
        #expect(rest.movement == MovementFact(steps: 9120, exerciseMinutes: nil, daylightMinutes: nil))
        #expect(rest.workouts.map(\.id) == ["day"])
        #expect(!rest.isEmpty)
    }

    /// A day with no Health data is empty, and so is a day whose stress estimate has no level.
    @Test func emptyHealthIsEmpty() async {
        let day = await HealthDayLoader.load(day: Self.day, reader: FakeHealth(), timeZone: Self.zone)

        #expect(day.isEmpty)
        #expect(
            day
                == HealthDay(
                    sleep: nil, stress: .notEnoughData(hrvDays: 0), mood: nil, movement: nil, workouts: [],
                    weekWorkouts: 0))
        #expect(day.sleep?.trend == nil)

        #expect(HealthDay(stress: .notEnoughData(hrvDays: 13)).isEmpty)
        #expect(HealthDay(stress: .noHRVForDay).isEmpty)
        let level = StressEstimate.level(
            .normal, factors: [StressFactor(kind: .hrv, value: 50, usual: 50, z: 0, text: "HRV as usual")],
            baselineFrom: "2026-11-19", baselineTo: "2026-12-18")
        #expect(!HealthDay(stress: level).isEmpty)
    }

    /// The loader reads each stress input once for the day and the 30 days before: HRV, wrist temperature and
    /// breathing rate over [the night window of 30 days before, the journal day's end), and the resting heart rate
    /// and the nights it reads anyway. The estimate has each per-day value: HRV during the night's sleep (the day and
    /// 20 nights before have it: sleep mode, so no daytime sample counts), the resting heart rate of the calendar day,
    /// the night's sleep, and the night means of wrist temperature and breathing rate.
    @Test func loaderBuildsStressInputs() async throws {
        let health = FakeHealth(
            sleep: Self.nights, averages: [.resting: Self.averages(usual: 60, day: 58)], samples: Self.stressSamples)

        let day = await HealthDayLoader.load(day: Self.day, reader: health, timeZone: Self.zone)
        let calls = health.recorded

        let window = DateInterval(start: Self.at(11, 18, 18), end: Self.at(12, 20, 5))
        #expect(calls.samples.count == 3)
        #expect(Set(calls.samples.map(\.metric)) == [.hrv, .wristTemperature, .breathing])
        #expect(calls.samples.allSatisfy { $0.interval == window })
        #expect(calls.sleep == [DateInterval(start: Self.at(11, 18, 18), end: Self.at(12, 19, 12))])
        #expect(calls.averages.map(\.metric) == [.resting])

        guard case .level(let level, let factors, let from, let to)? = day.stress else {
            Issue.record("no level: \(String(describing: day.stress))")
            return
        }
        #expect(factors.map(\.kind) == [.hrv, .resting, .sleep, .wristTemperature, .breathing])
        // HRV: the mean of the night's samples (40 and 44) against the nights before (50); the afternoons' 80 and
        // 30 ms do not count.
        #expect(factors.map(\.value) == [42, 58, 21_900, 35.5, 16])
        #expect(factors.map(\.usual) == [50, 60, 28_800, 35, 14])
        #expect(
            factors.map(\.text) == [
                "HRV 16% below your normal", "resting heart rate \u{2212}2 bpm",
                "slept 6 h 5 min, 1 h 55 min less than usual", "wrist temperature +0.5 °C",
                "breathing rate +2.0 per minute",
            ])
        #expect(level == .high)
        #expect(from == "2026-11-29")
        #expect(to == "2026-12-18")
        #expect(!day.isEmpty)
    }

    /// An entry for a past day reads that day and its own 30 days before: its usual values come from those days, and
    /// the days after it never count.
    @Test func pastDayUsesItsOwnBaseline() async throws {
        // 50 ms and 60 bpm on the 30 days before 10 December, 40 ms and 66 bpm on it, 30 ms and 80 bpm after it.
        var hrv: [(date: Date, value: Double)] = []
        var resting: [String: Double] = [:]
        for offset in -30...9 {
            let date = Self.at(12, 10, plus: offset, 15)
            let (ms, bpm): (Double, Double) = offset < 0 ? (50, 60) : offset == 0 ? (40, 66) : (30, 80)
            hrv.append((date: date, value: ms))
            resting[EntryDay.string(from: date, timeZone: Self.zone)] = bpm
        }
        let health = FakeHealth(averages: [.resting: resting], samples: [.hrv: hrv])

        let past = await HealthDayLoader.load(day: "2026-12-10", reader: health, timeZone: Self.zone)
        let calls = health.recorded

        let window = DateInterval(start: Self.at(11, 9, 18), end: Self.at(12, 11, 5))
        #expect(calls.samples.count == 3)
        #expect(calls.samples.allSatisfy { $0.interval == window })
        #expect(calls.sleep == [DateInterval(start: Self.at(11, 9, 18), end: Self.at(12, 10, 12))])
        #expect(calls.averages.first?.start == Self.at(11, 10, 0))
        #expect(calls.averages.first?.days == 31)
        guard case .level(_, let factors, let from, let to)? = past.stress else {
            Issue.record("no level: \(String(describing: past.stress))")
            return
        }
        #expect(factors.map(\.kind) == [.hrv, .resting])
        #expect(factors.map(\.value) == [40, 66])
        #expect(factors.map(\.usual) == [50, 60])
        #expect(from == "2026-11-10")
        #expect(to == "2026-12-09")

        // The same Health on 19 December: that day's own values and 30 days before.
        let today = await HealthDayLoader.load(day: Self.day, reader: health, timeZone: Self.zone)
        guard case .level(_, let todayFactors, let todayFrom, let todayTo)? = today.stress else {
            Issue.record("no level: \(String(describing: today.stress))")
            return
        }
        #expect(todayFactors.map(\.value) == [30, 80])
        #expect(todayFrom == "2026-11-19")
        #expect(todayTo == "2026-12-18")
    }

    /// A stress read that fails leaves its factor out and the others stay. Without sleep, HRV counts over the journal
    /// day. Without HRV there is no level.
    @Test func failingStressReadLeavesItsFactorOut() async throws {
        let health = FakeHealth(
            sleep: nil, averages: [.resting: Self.averages(usual: 60, day: 58)], samples: Self.stressSamples,
            failsSamples: [.wristTemperature])
        let day = await HealthDayLoader.load(day: Self.day, reader: health, timeZone: Self.zone)
        guard case .level(_, let factors, _, _)? = day.stress else {
            Issue.record("no level: \(String(describing: day.stress))")
            return
        }
        #expect(factors.map(\.kind) == [.hrv, .resting, .breathing])
        #expect(factors.first?.value == 80)

        let noHRV = FakeHealth(
            sleep: Self.nights, averages: [.resting: Self.averages(usual: 60, day: 58)], samples: Self.stressSamples,
            failsSamples: [.hrv])
        let withoutHRV = await HealthDayLoader.load(day: Self.day, reader: noHRV, timeZone: Self.zone)
        #expect(withoutHRV.stress == .notEnoughData(hrvDays: 0))
        #expect(withoutHRV.sleep?.night.asleep == 21900)
    }

    /// The card reads the distances a workout's tile shows; it reads only, so it asks to share nothing.
    @Test func readSetHasWorkoutDistances() {
        let types = HealthKitReader.readTypes
        #expect(types.contains(HKQuantityType(.distanceWalkingRunning)))
        #expect(types.contains(HKQuantityType(.distanceCycling)))
        #expect(types.contains(HKQuantityType(.distanceSwimming)))
        #expect(types.contains(HKObjectType.workoutType()))
    }

    /// The stress estimate reads HRV, resting heart rate, sleep, the wrist temperature during sleep and the breathing
    /// rate.
    @Test func readSetHasStressInputs() {
        let types = HealthKitReader.readTypes
        #expect(types.contains(HKQuantityType(.heartRateVariabilitySDNN)))
        #expect(types.contains(HKQuantityType(.restingHeartRate)))
        #expect(types.contains(HKCategoryType(.sleepAnalysis)))
        #expect(types.contains(HKQuantityType(.appleSleepingWristTemperature)))
        #expect(types.contains(HKQuantityType(.respiratoryRate)))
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
