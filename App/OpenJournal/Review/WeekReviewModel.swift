import Foundation
import Observation
import OpenJournalCore

/// The calendar's "Week in review" card. On a Sunday (today's journal day, so until 05:00 on Monday) it holds the
/// facts of the 7 journal days Monday … Sunday that end today (`WeekReview.facts`), and, from Apple Health, the week's
/// sleep average and workouts. On any other day it holds nothing and reads nothing.
///
/// Health is read only when this iPhone has it and the "Your day" card was on when the app made the model
/// (`choiceOn`), through the app's one reader; the model never asks for access. Each part is read on its own: a part
/// that fails is left out. The facts follow the journal's entries while the model lives, so a review written from the
/// card counts at once.
///
/// What it reads lives in memory only: nothing is logged, stored, sent or written to UserDefaults. The app makes the
/// model at unlock (and again when the journal day or the "Your day" choice changed, `AppModel.refreshWeekReview()`);
/// the lock calls `clear()` and drops it, so a page that still holds the model shows nothing, reads nothing more, and a
/// read that ends after `clear()` stores nothing.
@MainActor @Observable
final class WeekReviewModel {
    /// Today's journal day when the app made the model ("yyyy-MM-dd").
    let today: String
    /// The "Your day" card was on when the app made the model: Health may be read.
    let choiceOn: Bool
    /// The week's facts on a Sunday after `load()`; nil before, on other days, and after `clear()`.
    private(set) var facts: WeekReviewFacts?
    /// The mean time asleep of the week's nights with data, with at least `minimumNights` of them; nil without.
    private(set) var sleepAverage: TimeInterval?
    /// The workouts in Health that start in the week (`DayWindows.week`); nil without Health or when the read failed.
    private(set) var healthWorkouts: Int?

    /// Fewer nights with data than this: no sleep average.
    nonisolated static let minimumNights = 3

    /// The open journal; nil after `clear()`.
    @ObservationIgnored private var repository: JournalRepository?
    @ObservationIgnored private let health: (any HealthReading)?
    @ObservationIgnored private let timeZone: TimeZone
    /// Bumped by each Health read and by `clear()`: only the newest read stores its values.
    @ObservationIgnored private var generation = 0
    /// The facts follow the entries (one observation at a time).
    @ObservationIgnored private var followsEntries = false

    /// `today` is today's journal day; `health` nil: no Health on this iPhone. It asks and reads nothing.
    init(
        repository: JournalRepository, health: (any HealthReading)?, choiceOn: Bool, today: String,
        timeZone: TimeZone = .current
    ) {
        self.repository = repository
        self.health = health
        self.choiceOn = choiceOn
        self.today = today
        self.timeZone = timeZone
    }

    /// On a Sunday: sets the facts (and follows the entries from now on), then reads Health when it may. Each read's
    /// values replace the last ones when it ends, unless its task was cancelled. Nothing on other days and after
    /// `clear()`.
    func load() async {
        guard repository != nil, WeekReview.isReviewDay(today) else { return }
        followEntries()
        guard choiceOn, let health, health.isAvailable else { return }
        generation += 1
        let mine = generation
        let (today, timeZone) = (today, timeZone)
        async let sleep = Self.sleepAverage(endingOn: today, reader: health, timeZone: timeZone)
        async let workouts = Self.workoutCount(endingOn: today, reader: health, timeZone: timeZone)
        let (average, count) = await (sleep, workouts)
        // The lock, or a newer read, came in while this one ran: its values never show. A cancelled read (the page went
        // away) stores nothing either: its reads failed for that, so the last values stay.
        guard mine == generation, !Task.isCancelled else { return }
        sleepAverage = average
        healthWorkouts = count
    }

    /// The journal locked: no facts, no Health values, and no read from now on (a running one stores nothing).
    func clear() {
        generation += 1
        repository = nil
        facts = nil
        sleepAverage = nil
        healthWorkouts = nil
    }

    /// Sets `facts` from the entries now, and again after each change of the entries, until `clear()`.
    private func followEntries() {
        guard let repository, !followsEntries else { return }
        followsEntries = true
        let today = today
        facts = withObservationTracking {
            WeekReview.facts(entries: repository.entries, endingOn: today)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.followsEntries = false
                self.followEntries()
            }
        }
    }

    // MARK: Health

    /// The mean time asleep of the nights that end on Monday … Sunday (`SleepNights`), from one read over
    /// [the Monday night's window start, the Sunday night's window end). Nil with fewer than `minimumNights` nights
    /// with data, and when the read fails.
    nonisolated static func sleepAverage(endingOn day: String, reader: any HealthReading, timeZone: TimeZone) async
        -> TimeInterval?
    {
        guard let last = CalendarDay(day) else { return nil }
        let days = (0..<7).map { last.adding(days: $0 - 6).text }
        guard let first = SleepNights.window(endingOn: days[0], timeZone: timeZone),
            let end = SleepNights.window(endingOn: day, timeZone: timeZone), first.start <= end.end
        else { return nil }
        do {
            let samples = try await reader.sleepSamples(in: DateInterval(start: first.start, end: end.end))
            let nights = SleepNights.nights(endingOn: days, samples: samples, timeZone: timeZone)
            guard nights.count >= minimumNights else { return nil }
            return nights.values.map(\.asleep).reduce(0, +) / Double(nights.count)
        } catch {
            return nil
        }
    }

    /// How many workouts start in the 7 journal days that end on `day`; nil when the read fails.
    nonisolated static func workoutCount(endingOn day: String, reader: any HealthReading, timeZone: TimeZone) async
        -> Int?
    {
        guard let week = DayWindows.week(endingOn: day, timeZone: timeZone) else { return nil }
        return try? await reader.workouts(in: week).count
    }
}
