import Foundation
import HealthKit
import OpenJournalCore

enum HeartMetric: Sendable {
    case hrv, resting
}

enum MovementMetric: Sendable {
    case steps, exerciseMinutes, daylightMinutes
}

/// What the "Your day" card reads from Apple Health. Read only: nothing is ever written to Health, and nothing read
/// here is stored, logged or sent anywhere.
protocol HealthReading: Sendable {
    /// False where Health keeps no data (`HKHealthStore.isHealthDataAvailable()`).
    var isAvailable: Bool { get }
    /// True while the system still has to ask for read access. Health hides read denials: once asked, this is false
    /// whatever the user chose.
    func needsRequest() async -> Bool
    /// Shows the system's Health access sheet when it has not been shown yet.
    func requestAccess() async
    /// The sleep samples that overlap `interval`.
    func sleepSamples(in interval: DateInterval) async throws -> [SleepSample]
    /// The average of each of the `days` days from `start` (one-day buckets from `start`), keyed by "yyyy-MM-dd": HRV
    /// by journal day (05:00 to 05:00 in `timeZone`, `start` at 05:00), resting heart rate by calendar day (`start` at
    /// 00:00), because the Watch writes one resting sample per calendar day, just after midnight. A day with no
    /// samples has no key.
    func dailyAverages(_ metric: HeartMetric, from start: Date, days: Int, timeZone: TimeZone) async throws
        -> [String: Double]
    /// The total over `interval` (steps, or minutes); nil when Health has none.
    func total(_ metric: MovementMetric, in interval: DateInterval) async throws -> Double?
    /// The workouts that start in `interval`.
    func workouts(in interval: DateInterval) async throws -> [WorkoutFact]
}

/// Apple Health through HealthKit.
struct HealthKitReader: HealthReading {
    private let store = HKHealthStore()

    private init() {}

    /// Nil where Health keeps no data.
    static func available() -> HealthKitReader? {
        HKHealthStore.isHealthDataAvailable() ? HealthKitReader() : nil
    }

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// Everything the card reads. It shares (writes) nothing. A workout's distance needs the distance types too.
    static var readTypes: Set<HKObjectType> {
        [
            HKCategoryType(.sleepAnalysis), HKQuantityType(.heartRateVariabilitySDNN),
            HKQuantityType(.restingHeartRate), HKQuantityType(.stepCount), HKQuantityType(.appleExerciseTime),
            HKQuantityType(.timeInDaylight), HKObjectType.workoutType(), HKQuantityType(.distanceWalkingRunning),
            HKQuantityType(.distanceCycling), HKQuantityType(.distanceSwimming),
        ]
    }

    func needsRequest() async -> Bool {
        let status = try? await store.statusForAuthorizationRequest(toShare: [], read: Self.readTypes)
        return status == .shouldRequest
    }

    func requestAccess() async {
        // A failed request changes nothing: the card then finds no data and says so.
        try? await store.requestAuthorization(toShare: [], read: Self.readTypes)
    }

    func sleepSamples(in interval: DateInterval) async throws -> [SleepSample] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: Self.overlapping(interval))],
            sortDescriptors: [SortDescriptor(\.startDate)])
        return try await descriptor.result(for: store).compactMap { sample in
            Self.stage(sample.value).map { SleepSample(stage: $0, start: sample.startDate, end: sample.endDate) }
        }
    }

    func dailyAverages(_ metric: HeartMetric, from start: Date, days: Int, timeZone: TimeZone) async throws
        -> [String: Double]
    {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard days > 0, let end = calendar.date(byAdding: .day, value: days, to: start) else { return [:] }
        let (type, unit) = Self.quantity(metric)
        let descriptor = HKStatisticsCollectionQueryDescriptor(
            predicate: .quantitySample(type: type, predicate: Self.overlapping(DateInterval(start: start, end: end))),
            options: .discreteAverage, anchorDate: start, intervalComponents: DateComponents(day: 1))
        var result: [String: Double] = [:]
        for statistics in try await descriptor.result(for: store).statistics() {
            guard let average = statistics.averageQuantity() else { continue }
            let key = Self.dayKey(metric, start: statistics.startDate, end: statistics.endDate, timeZone: timeZone)
            result[key] = average.doubleValue(for: unit)
        }
        return result
    }

    /// The day a bucket of `dailyAverages` counts for: the day of its middle, so a daylight saving change that moves
    /// the bucket's ends by an hour does not move its day. Resting heart rate: the calendar day; HRV: the journal day.
    static func dayKey(_ metric: HeartMetric, start: Date, end: Date, timeZone: TimeZone) -> String {
        let middle = start.addingTimeInterval(end.timeIntervalSince(start) / 2)
        return switch metric {
        case .resting: EntryDay.string(from: middle, timeZone: timeZone)
        case .hrv: EntryDay.journalDay(for: middle, timeZone: timeZone)
        }
    }

    func total(_ metric: MovementMetric, in interval: DateInterval) async throws -> Double? {
        let (type, unit) = Self.quantity(metric)
        let descriptor = HKStatisticsQueryDescriptor(
            predicate: .quantitySample(type: type, predicate: Self.overlapping(interval)), options: .cumulativeSum)
        do {
            return try await descriptor.result(for: store)?.sumQuantity()?.doubleValue(for: unit)
        } catch let error where Self.isNoData(error) {
            return nil
        }
    }

    /// Health's "no data" error (a statistics query over a span with no samples): no total, not a failure.
    static func isNoData(_ error: any Error) -> Bool {
        (error as? HKError)?.code == .errorNoData
    }

    func workouts(in interval: DateInterval) async throws -> [WorkoutFact] {
        let startsInside = HKQuery.predicateForSamples(
            withStart: interval.start, end: interval.end, options: .strictStartDate)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.workout(startsInside)], sortDescriptors: [SortDescriptor(\.startDate)])
        return try await descriptor.result(for: store).map { workout in
            let names = WorkoutNames.names(workout.workoutActivityType)
            return WorkoutFact(
                id: workout.uuid.uuidString, name: names.name, noun: names.noun, start: workout.startDate,
                duration: workout.duration, distance: Self.distance(of: workout))
        }
    }

    // MARK: Mappings

    private static func overlapping(_ interval: DateInterval) -> NSPredicate {
        HKQuery.predicateForSamples(withStart: interval.start, end: interval.end)
    }

    private static func stage(_ value: Int) -> SleepStage? {
        switch HKCategoryValueSleepAnalysis(rawValue: value) {
        case .inBed: .inBed
        case .asleepUnspecified: .unspecified
        case .awake: .awake
        case .asleepCore: .core
        case .asleepDeep: .deep
        case .asleepREM: .rem
        default: nil
        }
    }

    private static func quantity(_ metric: HeartMetric) -> (HKQuantityType, HKUnit) {
        switch metric {
        case .hrv: (HKQuantityType(.heartRateVariabilitySDNN), .secondUnit(with: .milli))
        case .resting: (HKQuantityType(.restingHeartRate), .count().unitDivided(by: .minute()))
        }
    }

    private static func quantity(_ metric: MovementMetric) -> (HKQuantityType, HKUnit) {
        switch metric {
        case .steps: (HKQuantityType(.stepCount), .count())
        case .exerciseMinutes: (HKQuantityType(.appleExerciseTime), .minute())
        case .daylightMinutes: (HKQuantityType(.timeInDaylight), .minute())
        }
    }

    /// The sum of the workout's distances (walking and running, cycling, swimming, ...) in meters; nil without one.
    private static func distance(of workout: HKWorkout) -> Double? {
        let distances = workout.allStatistics
            .filter { $0.key.identifier.hasPrefix("HKQuantityTypeIdentifierDistance") }
            .compactMap { $0.value.sumQuantity()?.doubleValue(for: .meter()) }
        return distances.isEmpty ? nil : distances.reduce(0, +)
    }
}

/// How the card and its prompts name a workout.
enum WorkoutNames {
    static func names(_ type: HKWorkoutActivityType) -> (name: String, noun: String) {
        switch type {
        case .running: ("Running", "run")
        case .walking: ("Walking", "walk")
        case .hiking: ("Hiking", "hike")
        case .cycling: ("Cycling", "ride")
        case .swimming: ("Swimming", "swim")
        case .yoga: ("Yoga", "yoga")
        case .traditionalStrengthTraining, .functionalStrengthTraining: ("Strength training", "workout")
        case .highIntensityIntervalTraining: ("HIIT", "workout")
        case .elliptical: ("Elliptical", "workout")
        case .rowing: ("Rowing", "row")
        case .soccer: ("Soccer", "game")
        case .tennis: ("Tennis", "game")
        // `.dance` is deprecated since iOS 14: dance workouts are social or cardio dance.
        case .socialDance, .cardioDance: ("Dance", "dance")
        default: ("Workout", "workout")
        }
    }
}
