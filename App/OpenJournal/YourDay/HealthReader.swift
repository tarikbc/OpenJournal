import Foundation
import HealthKit
import OpenJournalCore

enum HeartMetric: Sendable {
    case hrv, resting
}

enum MovementMetric: Sendable {
    case steps, exerciseMinutes, daylightMinutes
}

/// The samples the stress estimate reads one by one: HRV (SDNN) in ms, the wrist temperature during sleep in °C, and
/// the breathing rate per minute.
enum SampleMetric: Sendable {
    case hrv, wristTemperature, breathing
}

/// What the "Your day" card reads from Apple Health. Read only (the mood check-in writes through `MoodHealthWriting`),
/// and nothing read here is stored, logged or sent anywhere.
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
    /// The State of Mind of the samples that start in `interval`: the last daily mood, else the last momentary
    /// emotion; nil when there is none.
    func stateOfMind(in interval: DateInterval) async throws -> MoodCheckIn?
    /// The samples of `metric` that overlap `interval`, each with its start, by start: HRV in ms, wrist temperature in
    /// °C, breathing rate per minute.
    func samples(_ metric: SampleMetric, in interval: DateInterval) async throws -> [(date: Date, value: Double)]
}

/// Whether OpenJournal may write State of Mind to Apple Health.
enum MoodWriteStatus: Sendable, Equatable {
    /// The system never asked.
    case notAsked
    case allowed
    case denied
}

/// Writes the user's own mood check-ins to Apple Health as State of Mind, only when the user turned it on in
/// Settings. Nothing written is stored, logged or sent anywhere else.
protocol MoodHealthWriting: Sendable {
    /// Health's sharing status for State of Mind, without asking.
    func writeStatus() -> MoodWriteStatus
    /// Shows the system's Health sheet for writing State of Mind when it has not been shown yet, then the status.
    func requestWrite() async -> MoodWriteStatus
    /// Writes `checkIn` as one daily mood at `date`.
    func save(_ checkIn: MoodCheckIn, at date: Date) async throws
}

/// Apple Health through HealthKit: the card's reads, and (as `MoodHealthWriting`) the mood check-in's writes, with one
/// `HKHealthStore`.
struct HealthKitReader: HealthReading {
    private let store = HKHealthStore()

    private init() {}

    /// Nil where Health keeps no data.
    static func available() -> HealthKitReader? {
        HKHealthStore.isHealthDataAvailable() ? HealthKitReader() : nil
    }

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// Everything the card reads. The card's request shares (writes) nothing; `requestWrite()` asks only to write State
    /// of Mind (`writeShareTypes`). A workout's distance needs the distance types too; the stress estimate needs the
    /// wrist temperature during sleep and the breathing rate.
    static var readTypes: Set<HKObjectType> {
        [
            HKCategoryType(.sleepAnalysis), HKQuantityType(.heartRateVariabilitySDNN),
            HKQuantityType(.restingHeartRate), HKQuantityType(.stepCount), HKQuantityType(.appleExerciseTime),
            HKQuantityType(.timeInDaylight), HKObjectType.workoutType(), HKQuantityType(.distanceWalkingRunning),
            HKQuantityType(.distanceCycling), HKQuantityType(.distanceSwimming), HKSampleType.stateOfMindType(),
            HKQuantityType(.appleSleepingWristTemperature), HKQuantityType(.respiratoryRate),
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

    func stateOfMind(in interval: DateInterval) async throws -> MoodCheckIn? {
        let startsInside = HKQuery.predicateForSamples(
            withStart: interval.start, end: interval.end, options: .strictStartDate)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.stateOfMind(startsInside)], sortDescriptors: [SortDescriptor(\.startDate)])
        return Self.dayMood(try await descriptor.result(for: store)).map(Self.checkIn)
    }

    func samples(_ metric: SampleMetric, in interval: DateInterval) async throws -> [(date: Date, value: Double)] {
        let (type, unit) = Self.quantity(metric)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.quantitySample(type: type, predicate: Self.overlapping(interval))],
            sortDescriptors: [SortDescriptor(\.startDate)])
        return try await descriptor.result(for: store).map {
            (date: $0.startDate, value: $0.quantity.doubleValue(for: unit))
        }
    }

    /// The day's mood: the last daily mood, else the last momentary emotion (by date). Nil without either.
    static func dayMood(_ samples: [HKStateOfMind]) -> HKStateOfMind? {
        let byDate = samples.sorted { $0.startDate < $1.startDate }
        return byDate.last { $0.kind == .dailyMood } ?? byDate.last { $0.kind == .momentaryEmotion }
    }

    /// A sample as a check-in: Apple's classification of its valence (as the Health app shows it; its raw values are
    /// the steps, 1 to 7), and the words this app knows, in order.
    static func checkIn(_ sample: HKStateOfMind) -> MoodCheckIn {
        MoodCheckIn(
            valence: MoodValence(rawValue: sample.valenceClassification.rawValue) ?? MoodValence(value: sample.valence),
            labels: sample.labels.compactMap { MoodLabel(healthKit: $0) },
            associations: sample.associations.compactMap { MoodAssociation(healthKit: $0) })
    }

    /// One daily mood at `date`: the step's value and Apple's words. Words that are not Apple's (`otherLabels`,
    /// `otherAssociations`) stay in the entry only.
    static func sample(_ checkIn: MoodCheckIn, at date: Date) -> HKStateOfMind {
        HKStateOfMind(
            date: date, kind: .dailyMood, valence: checkIn.valence.value, labels: checkIn.labels.map(\.healthKit),
            associations: checkIn.associations.map(\.healthKit))
    }

    static func writeStatus(_ status: HKAuthorizationStatus) -> MoodWriteStatus {
        switch status {
        case .sharingAuthorized: .allowed
        case .sharingDenied: .denied
        case .notDetermined: .notAsked
        @unknown default: .notAsked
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

    private static func quantity(_ metric: SampleMetric) -> (HKQuantityType, HKUnit) {
        switch metric {
        case .hrv: (HKQuantityType(.heartRateVariabilitySDNN), .secondUnit(with: .milli))
        case .wristTemperature: (HKQuantityType(.appleSleepingWristTemperature), .degreeCelsius())
        case .breathing: (HKQuantityType(.respiratoryRate), .count().unitDivided(by: .minute()))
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

/// The mood check-in's writes, with the reader's own `HKHealthStore` (the app keeps one for its life).
extension HealthKitReader: MoodHealthWriting {
    func writeStatus() -> MoodWriteStatus {
        Self.writeStatus(store.authorizationStatus(for: HKSampleType.stateOfMindType()))
    }

    /// What Settings' "Save moods to Apple Health" asks: to write State of Mind, and to read nothing (read access is
    /// asked only from the "Your day" card).
    static var writeShareTypes: Set<HKSampleType> { [HKSampleType.stateOfMindType()] }
    static var writeReadTypes: Set<HKObjectType> { [] }

    func requestWrite() async -> MoodWriteStatus {
        // A failed request changes nothing: the status then says what Health allows.
        try? await store.requestAuthorization(toShare: Self.writeShareTypes, read: Self.writeReadTypes)
        return writeStatus()
    }

    func save(_ checkIn: MoodCheckIn, at date: Date) async throws {
        try await store.save(Self.sample(checkIn, at: date))
    }
}

/// Apple's State of Mind words by name: one switch each way. Every `MoodLabel` has Apple's label and back.
extension MoodLabel {
    var healthKit: HKStateOfMind.Label {
        switch self {
        case .amazed: .amazed
        case .amused: .amused
        case .angry: .angry
        case .annoyed: .annoyed
        case .anxious: .anxious
        case .ashamed: .ashamed
        case .brave: .brave
        case .calm: .calm
        case .confident: .confident
        case .content: .content
        case .disappointed: .disappointed
        case .discouraged: .discouraged
        case .disgusted: .disgusted
        case .drained: .drained
        case .embarrassed: .embarrassed
        case .excited: .excited
        case .frustrated: .frustrated
        case .grateful: .grateful
        case .guilty: .guilty
        case .happy: .happy
        case .hopeful: .hopeful
        case .hopeless: .hopeless
        case .indifferent: .indifferent
        case .irritated: .irritated
        case .jealous: .jealous
        case .joyful: .joyful
        case .lonely: .lonely
        case .overwhelmed: .overwhelmed
        case .passionate: .passionate
        case .peaceful: .peaceful
        case .proud: .proud
        case .relieved: .relieved
        case .sad: .sad
        case .satisfied: .satisfied
        case .scared: .scared
        case .stressed: .stressed
        case .surprised: .surprised
        case .worried: .worried
        }
    }

    /// Nil for a label this app does not know (a newer one).
    init?(healthKit label: HKStateOfMind.Label) {
        switch label {
        case .amazed: self = .amazed
        case .amused: self = .amused
        case .angry: self = .angry
        case .annoyed: self = .annoyed
        case .anxious: self = .anxious
        case .ashamed: self = .ashamed
        case .brave: self = .brave
        case .calm: self = .calm
        case .confident: self = .confident
        case .content: self = .content
        case .disappointed: self = .disappointed
        case .discouraged: self = .discouraged
        case .disgusted: self = .disgusted
        case .drained: self = .drained
        case .embarrassed: self = .embarrassed
        case .excited: self = .excited
        case .frustrated: self = .frustrated
        case .grateful: self = .grateful
        case .guilty: self = .guilty
        case .happy: self = .happy
        case .hopeful: self = .hopeful
        case .hopeless: self = .hopeless
        case .indifferent: self = .indifferent
        case .irritated: self = .irritated
        case .jealous: self = .jealous
        case .joyful: self = .joyful
        case .lonely: self = .lonely
        case .overwhelmed: self = .overwhelmed
        case .passionate: self = .passionate
        case .peaceful: self = .peaceful
        case .proud: self = .proud
        case .relieved: self = .relieved
        case .sad: self = .sad
        case .satisfied: self = .satisfied
        case .scared: self = .scared
        case .stressed: self = .stressed
        case .surprised: self = .surprised
        case .worried: self = .worried
        @unknown default: return nil
        }
    }
}

/// Apple's State of Mind associations by name: one switch each way.
extension MoodAssociation {
    var healthKit: HKStateOfMind.Association {
        switch self {
        case .community: .community
        case .currentEvents: .currentEvents
        case .dating: .dating
        case .education: .education
        case .family: .family
        case .fitness: .fitness
        case .friends: .friends
        case .health: .health
        case .hobbies: .hobbies
        case .identity: .identity
        case .money: .money
        case .partner: .partner
        case .selfCare: .selfCare
        case .spirituality: .spirituality
        case .tasks: .tasks
        case .travel: .travel
        case .weather: .weather
        case .work: .work
        }
    }

    /// Nil for an association this app does not know (a newer one).
    init?(healthKit association: HKStateOfMind.Association) {
        switch association {
        case .community: self = .community
        case .currentEvents: self = .currentEvents
        case .dating: self = .dating
        case .education: self = .education
        case .family: self = .family
        case .fitness: self = .fitness
        case .friends: self = .friends
        case .health: self = .health
        case .hobbies: self = .hobbies
        case .identity: self = .identity
        case .money: self = .money
        case .partner: self = .partner
        case .selfCare: self = .selfCare
        case .spirituality: self = .spirituality
        case .tasks: self = .tasks
        case .travel: self = .travel
        case .weather: self = .weather
        case .work: self = .work
        @unknown default: return nil
        }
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
