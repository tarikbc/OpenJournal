#if DEBUG
import Foundation
import OpenJournalCore
import Synchronization

/// Fake sources for the "Your day" card in UI tests and screenshots. Everything is made up and relative to the asked
/// day: no real person, address or Health data, and nothing is read from the iPhone.

/// "Was the access asked yet?", shared by the copies of a demo source.
private final class DemoAsked: Sendable {
    private let asked = Mutex(false)
    var value: Bool { asked.withLock { $0 } }
    func set() { asked.withLock { $0 = true } }
}

private enum DemoClock {
    static let zone = TimeZone.current

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    /// `hour`:`minute` on the calendar day of `date`, moved `days` days.
    static func time(_ hour: Int, _ minute: Int, on date: Date, days: Int = 0) -> Date {
        let calendar = calendar
        let moved = calendar.date(byAdding: .day, value: days, to: date) ?? date
        return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: moved) ?? moved
    }
}

/// The demo Health's mood writes, in memory only, shared by the copies of a demo source.
private final class DemoMoodWrites: Sendable {
    private struct State {
        var asked = false
        var saved: [(checkIn: MoodCheckIn, date: Date)] = []
    }

    private let state = Mutex(State())
    var asked: Bool { state.withLock { $0.asked } }
    var saved: [(checkIn: MoodCheckIn, date: Date)] { state.withLock { $0.saved } }
    func ask() { state.withLock { $0.asked = true } }
    func save(_ checkIn: MoodCheckIn, at date: Date) { state.withLock { $0.saved.append((checkIn, date)) } }
}

/// Health: a short night against 30 nights of 7 h 30 min, lower HRV, a higher resting heart rate, a warmer wrist and
/// faster breathing than on the 30 days before (the stress estimate is "Elevated"), a "Calm · Work" mood, steps and
/// one run. The asked day is the last day of each read (the loader reads the 30 days before it with it).
/// `-uitest-no-health` makes it hold no data at all. As a mood writer it allows writing once asked, and records each
/// write in memory.
struct DemoHealth: HealthReading {
    private let asked = DemoAsked()
    private let writes = DemoMoodWrites()
    private static var isEmpty: Bool { CommandLine.arguments.contains("-uitest-no-health") }

    var isAvailable: Bool { true }

    func needsRequest() async -> Bool { !asked.value }

    func requestAccess() async { asked.set() }

    func sleepSamples(in interval: DateInterval) async throws -> [SleepSample] {
        if Self.isEmpty { return [] }
        // The night of the last day ends on the morning of the day the interval ends on (it ends at noon).
        let lastMorning = interval.end
        var samples: [SleepSample] = []
        for back in 0...31 {
            let morning = DemoClock.time(6, 20, on: lastMorning, days: -back)
            let isLast = back == 0
            let night = isLast ? Self.shortNight(morning: morning) : Self.usualNight(morning: morning)
            samples += night.filter { $0.end > interval.start && $0.start < interval.end }
        }
        return samples.sorted { $0.start < $1.start }
    }

    /// 23:55 to 06:20: 6 h 05 min asleep (core 3 h 55 min, deep 50 min, REM 1 h 20 min) and 20 min awake.
    private static func shortNight(morning: Date) -> [SleepSample] {
        let bed = DemoClock.time(23, 55, on: morning, days: -1)
        var cursor = bed
        return [(SleepStage.core, 120), (.deep, 50), (.awake, 20), (.core, 115), (.rem, 80)].map { stage, minutes in
            defer { cursor = cursor.addingTimeInterval(Double(minutes) * 60) }
            return SleepSample(stage: stage, start: cursor, end: cursor.addingTimeInterval(Double(minutes) * 60))
        }
    }

    /// 23:30 to 07:00, all asleep: 7 h 30 min.
    private static func usualNight(morning: Date) -> [SleepSample] {
        let bed = DemoClock.time(23, 30, on: morning, days: -1)
        return [SleepSample(stage: .core, start: bed, end: bed.addingTimeInterval(450 * 60))]
    }

    func dailyAverages(_ metric: HeartMetric, from start: Date, days: Int, timeZone: TimeZone) async throws
        -> [String: Double]
    {
        if Self.isEmpty { return [:] }
        let calendar = DemoClock.calendar
        let parts = calendar.dateComponents([.year, .month, .day], from: start)
        guard let year = parts.year, let month = parts.month, let day = parts.day,
            let first = CalendarDay(year: year, month: month, day: day)
        else { return [:] }
        var averages: [String: Double] = [:]
        for index in 0..<days {
            let isLast = index == days - 1
            let value: Double =
                switch metric {
                case .hrv: isLast ? 38 : 52
                // 54, 56 and 58 bpm in turn (usually 56), 59 on the day.
                case .resting: isLast ? 59 : [54, 56, 58][index % 3]
                }
            averages[first.adding(days: index).text] = value
        }
        return averages
    }

    /// One sample at 03:00 of each morning, during that night's sleep. The interval ends at 05:00 after the asked day.
    func samples(_ metric: SampleMetric, in interval: DateInterval) async throws -> [(date: Date, value: Double)] {
        if Self.isEmpty { return [] }
        var samples: [(date: Date, value: Double)] = []
        for back in 0...31 {
            let date = DemoClock.time(3, 0, on: interval.end, days: -1 - back)
            guard date >= interval.start, date < interval.end else { continue }
            samples.append((date: date, value: Self.sample(metric, daysBefore: back)))
        }
        return samples.sorted { $0.date < $1.date }
    }

    /// The asked day (0 days before): HRV 46 ms, wrist temperature 35.3 °C, breathing 15.4 per minute. The days before
    /// take three values in turn, around a usual 52 ms, 35.2 °C and 15 per minute.
    private static func sample(_ metric: SampleMetric, daysBefore: Int) -> Double {
        let turn = daysBefore % 3
        return switch metric {
        case .hrv: daysBefore == 0 ? 46 : [48, 52, 56][turn]
        case .wristTemperature: daysBefore == 0 ? 35.3 : [35.1, 35.2, 35.3][turn]
        case .breathing: daysBefore == 0 ? 15.4 : [14.6, 15.0, 15.4][turn]
        }
    }

    func total(_ metric: MovementMetric, in interval: DateInterval) async throws -> Double? {
        if Self.isEmpty { return nil }
        return switch metric {
        case .steps: 9_120
        case .exerciseMinutes: 41
        case .daylightMinutes: 64
        }
    }

    func workouts(in interval: DateInterval) async throws -> [WorkoutFact] {
        if Self.isEmpty { return [] }
        // The interval ends at 05:00 after the day: the day's 07:10 is 21 h 50 min before.
        let run = interval.end.addingTimeInterval(-(21 * 3600 + 50 * 60))
        let earlier = [
            WorkoutFact(
                id: "demo-run", name: "Running", noun: "run", start: run, duration: 31 * 60, distance: 5_240),
            WorkoutFact(
                id: "demo-walk", name: "Walking", noun: "walk", start: run.addingTimeInterval(-2 * 86_400),
                duration: 40 * 60, distance: 3_100),
            WorkoutFact(
                id: "demo-cycle", name: "Cycling", noun: "ride", start: run.addingTimeInterval(-4 * 86_400),
                duration: 50 * 60, distance: 14_000),
        ]
        return earlier.filter { interval.contains($0.start) }
    }

    func stateOfMind(in interval: DateInterval) async throws -> MoodCheckIn? {
        if Self.isEmpty { return nil }
        return MoodCheckIn(valence: .pleasant, labels: [.calm], associations: [.work])
    }

    /// The check-ins written so far, with their dates.
    var savedMoods: [(checkIn: MoodCheckIn, date: Date)] { writes.saved }
}

extension DemoHealth: MoodHealthWriting {
    func writeStatus() -> MoodWriteStatus { writes.asked ? .allowed : .notAsked }

    func requestWrite() async -> MoodWriteStatus {
        writes.ask()
        return writeStatus()
    }

    func save(_ checkIn: MoodCheckIn, at date: Date) async throws {
        writes.save(checkIn, at: date)
    }
}

/// Calendar: "not asked" until `requestAccess`, then allowed with two events. `-uitest-calendar-denied` makes it
/// answer "denied".
struct DemoCalendar: CalendarReading {
    private let asked = DemoAsked()
    private static var denied: Bool { CommandLine.arguments.contains("-uitest-calendar-denied") }

    func access() -> CalendarAccess {
        if Self.denied { return .denied }
        return asked.value ? .allowed : .notAsked
    }

    func requestAccess() async -> CalendarAccess {
        asked.set()
        return access()
    }

    func events(in interval: DateInterval) async -> [EventFact] {
        guard access() == .allowed else { return [] }
        // The interval starts at 05:00 of the day.
        let day = interval.start
        return [
            EventFact(
                id: "demo-lunch", title: "Lunch with Ana", start: DemoClock.time(12, 30, on: day),
                end: DemoClock.time(13, 30, on: day), isAllDay: false),
            EventFact(
                id: "demo-dentist", title: "Dentist", start: DemoClock.time(17, 0, on: day),
                end: DemoClock.time(17, 45, on: day), isAllDay: false),
        ]
    }
}

/// Photo places: two parks and districts of São Paulo (made-up visits).
struct DemoDayPlaces: DayPlaceFinding {
    func places(onDay day: String) async -> [PhotoPlace] {
        guard let range = LibraryPhotos.range(ofDay: day, in: DemoClock.zone) else { return [] }
        let midnight = range.start
        return [
            PhotoPlace(
                place: Place(
                    name: "Ibirapuera Park", address: "São Paulo", latitude: -23.5874, longitude: -46.6576,
                    source: .photo),
                first: DemoClock.time(10, 20, on: midnight), last: DemoClock.time(11, 40, on: midnight), count: 4),
            PhotoPlace(
                place: Place(
                    name: "Vila Madalena", address: "São Paulo", latitude: -23.5560, longitude: -46.6916,
                    source: .photo),
                first: DemoClock.time(15, 0, on: midnight), last: DemoClock.time(15, 30, on: midnight), count: 2),
        ]
    }
}
#endif
