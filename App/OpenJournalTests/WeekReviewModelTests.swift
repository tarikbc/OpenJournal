import Foundation
import OpenJournalCore
import Synchronization
import Testing
@testable import OpenJournal

/// The calendar's "Week in review": it shows on a Sunday (today's journal day, so also at 00:40 on Monday), reads Apple
/// Health only when the "Your day" card is on, never asks for access, and the lock leaves it holding nothing. "Write the
/// weekly review" opens a new entry on the Sunday with the review's title and body, which alone is nothing to keep.
/// Every test uses `FakeHealth`: never the iPhone's Health data.
@MainActor
struct WeekReviewModelTests {
    private static let zone = TimeZone(identifier: "America/Sao_Paulo")!
    private static let sunday = "2026-12-20"

    /// `hour:minute` on `day` December 2026 on the clocks of `zone`.
    private static func at(_ day: Int, _ hour: Int, _ minute: Int = 0, in zone: TimeZone = zone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let date = calendar.date(
            from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))
        else { preconditionFailure("not a time") }
        return date
    }

    /// `hour:minute` on `day` December 2026 on this iPhone's clock (the app's journal days).
    private static func local(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        at(day, hour, minute, in: .current)
    }

    /// The night that ends on the morning of `day` December: from 23:00 the evening before, `hours` long.
    private static func night(endingOn day: Int, hours: Double, in zone: TimeZone = zone) -> SleepSample {
        let start = at(day - 1, 23, in: zone)
        return SleepSample(stage: .core, start: start, end: start.addingTimeInterval(hours * 3600))
    }

    private static func run(_ id: String, _ day: Int, _ hour: Int, in zone: TimeZone = zone) -> WorkoutFact {
        WorkoutFact(id: id, name: "Running", noun: "run", start: at(day, hour, in: zone), duration: 1800)
    }

    private func entry(_ day: String, extras: [Extra] = [], places: [Place] = []) -> Entry {
        let written = Self.local(19, 21)
        return Entry(
            id: UUID(), day: day, timeZone: TimeZone.current.identifier, createdAt: written, updatedAt: written,
            title: "Notes", body: "Notes", places: places, extras: extras)
    }

    // MARK: Fakes

    /// Answers from fixed data and records every call. Its next sleep read can be held (`holdNextSleepRead`).
    private final class FakeHealth: HealthReading {
        struct Calls: Equatable {
            var sleep: [DateInterval] = []
            var workouts: [DateInterval] = []
            /// Requests for access and every other read: the week in review makes none.
            var other = 0
        }

        struct Failure: Error {}

        let isAvailable: Bool
        /// Nil: `sleepSamples` throws.
        private let sleep: [SleepSample]?
        /// Nil: `workouts` throws.
        private let workoutList: [WorkoutFact]?
        private let calls = Mutex(Calls())
        private let hold = Mutex<(arrived: TestGate, release: TestGate)?>(nil)

        init(available: Bool = true, sleep: [SleepSample]? = [], workouts: [WorkoutFact]? = []) {
            isAvailable = available
            self.sleep = sleep
            workoutList = workouts
        }

        var recorded: Calls { calls.withLock { $0 } }

        /// The next sleep read opens `arrived` when it starts, then waits for `release`. A read whose task was
        /// cancelled meanwhile then throws `CancellationError`, as HealthKit's does.
        func holdNextSleepRead() -> (arrived: TestGate, release: TestGate) {
            let gates = (arrived: TestGate(), release: TestGate())
            hold.withLock { $0 = gates }
            return gates
        }

        func needsRequest() async -> Bool {
            calls.withLock { $0.other += 1 }
            return true
        }

        func requestAccess() async { calls.withLock { $0.other += 1 } }

        func sleepSamples(in interval: DateInterval) async throws -> [SleepSample] {
            calls.withLock { $0.sleep.append(interval) }
            let held = hold.withLock { gates in
                defer { gates = nil }
                return gates
            }
            if let held {
                held.arrived.open()
                await held.release.wait()
                try Task.checkCancellation()
            }
            guard let sleep else { throw Failure() }
            return sleep.filter { $0.end > interval.start && $0.start < interval.end }
        }

        func dailyAverages(_ metric: HeartMetric, from start: Date, days: Int, timeZone: TimeZone) async throws
            -> [String: Double]
        {
            calls.withLock { $0.other += 1 }
            return [:]
        }

        func total(_ metric: MovementMetric, in interval: DateInterval) async throws -> Double? {
            calls.withLock { $0.other += 1 }
            return nil
        }

        func workouts(in interval: DateInterval) async throws -> [WorkoutFact] {
            calls.withLock { $0.workouts.append(interval) }
            guard let workoutList else { throw Failure() }
            return workoutList.filter { $0.start >= interval.start && $0.start < interval.end }
        }

        func stateOfMind(in interval: DateInterval) async throws -> MoodCheckIn? {
            calls.withLock { $0.other += 1 }
            return nil
        }

        func samples(_ metric: SampleMetric, in interval: DateInterval) async throws -> [(date: Date, value: Double)] {
            calls.withLock { $0.other += 1 }
            return []
        }
    }

    /// A wall clock that a test can move (`AppModel.currentDate`).
    private final class WallClock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    /// A set-up app on an in-memory server, with fake notifications and marker, and `health` as its Health reader.
    private struct Rig {
        let vault = MemoryVault()
        let api = InMemoryJournalAPI()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WeekReviewModelTests-\(UUID().uuidString)", isDirectory: true)
        var config: AppConfig
        let notifications = FakeNotifications()
        let marker = HabitMarker.temporary()

        init() throws {
            config = AppConfig(defaults: UserDefaults(suiteName: "WeekReviewModelTests-\(UUID().uuidString)")!)
            config.serverURL = URL(string: "https://journal.example.test")
            config.immichURL = URL(string: "https://immich.example.test")
            try vault.storeJournalKey(.generate())
            try vault.store("token", for: .deviceToken)
            try vault.store("immich", for: .immichAPIKey)
        }

        @MainActor func model(wall: WallClock, health: (any HealthReading)? = nil) -> AppModel {
            let api = api
            return AppModel(
                vault: vault, config: config, storeDirectory: directory, makeAPI: { _, _ in api },
                makeKeyringServer: { _, _ in api }, biometryLockedOut: { false }, currentDate: { wall.now },
                notificationCenter: NotificationCenter(), notifications: notifications, marker: marker,
                health: health, calendarEvents: nil, dayPlaces: nil, moodWriter: nil, moodInferrer: nil)
        }
    }

    /// A loaded repository on this iPhone holding `entries`.
    private func journal(_ entries: [Entry] = []) async throws -> TestJournal {
        let journal = try TestJournal()
        try await journal.repository.load()
        for entry in entries { _ = try await journal.repository.save(entry, original: nil) }
        return journal
    }

    /// Waits until `condition` holds: the facts follow a change of the entries in a task.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }

    // MARK: The card's day

    /// Review focus 4: the card shows when today's journal day is a Sunday: at 22:00 on Sunday, and at 00:40 on Monday
    /// (still Sunday's journal day); at 05:10 on Monday it does not. An entry written at 00:40 on Monday counts for
    /// Sunday: journal days, never the time it was written.
    @Test func cardOnlyOnSunday() async throws {
        let rig = try Rig()
        let wall = WallClock(Self.local(20, 22))
        let model = rig.model(wall: wall)
        #expect(model.weekReview == nil)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let late = EditorDraft(repository: repository, entry: nil, now: Self.local(21, 0, 40))
        late.text = "Late"
        #expect(await late.finish() == .saved)
        _ = try await repository.save(entry("2026-12-14"), original: nil)
        _ = try await repository.save(entry("2026-12-13"), original: nil)

        let sunday = try #require(model.weekReview)
        #expect(sunday.today == Self.sunday)
        await sunday.load()
        let facts = try #require(sunday.facts)
        #expect(facts.start == "2026-12-14" && facts.end == Self.sunday)
        #expect(facts.daysWritten == 2)
        // Nothing changed: the calendar's refresh keeps the model.
        model.refreshWeekReview()
        #expect(model.weekReview === sunday)

        // 00:40 on Monday is still Sunday's journal day.
        model.lockNow()
        wall.now = Self.local(21, 0, 40)
        await model.unlock()
        let afterMidnight = try #require(model.weekReview)
        await afterMidnight.load()
        #expect(afterMidnight.facts == facts)

        // 05:10 on Monday, with the journal still open: the calendar's refresh makes the model for Monday.
        wall.now = Self.local(21, 5, 10)
        model.refreshWeekReview()
        let monday = try #require(model.weekReview)
        #expect(monday !== afterMidnight)
        #expect(afterMidnight.facts == nil)
        #expect(monday.today == "2026-12-21")
        await monday.load()
        #expect(monday.facts == nil)
        // And after an unlock at 05:10.
        model.lockNow()
        await model.unlock()
        await model.weekReview?.load()
        #expect(model.weekReview?.facts == nil)
    }

    /// The facts follow the entries while the model lives (a review written from the card counts at once).
    @Test func factsFollowEntries() async throws {
        let journal = try await journal([entry("2026-12-15")])
        defer { journal.cleanUp() }
        let review = WeekReviewModel(
            repository: journal.repository, health: nil, choiceOn: false, today: Self.sunday, timeZone: Self.zone)
        #expect(review.facts == nil)
        await review.load()
        #expect(review.facts?.daysWritten == 1)
        _ = try await journal.repository.save(entry(Self.sunday, extras: [Extra(kind: "mood", text: "Calm")]), original: nil)
        #expect(await eventually { review.facts?.daysWritten == 2 })
        #expect(review.facts?.moods == ["Calm"])
        // A second load does not follow twice; the facts stay right.
        await review.load()
        _ = try await journal.repository.save(entry("2026-12-16"), original: nil)
        #expect(await eventually { review.facts?.daysWritten == 3 })
    }

    @Test func cardWords() {
        #expect(WeekReviewCopy.title == "Week in review")
        #expect(WeekReviewCopy.writeButton == "Write the weekly review")
        #expect(WeekReviewCopy.daysWritten(5) == "5 of 7 days written")
        #expect(WeekReviewCopy.daysWritten(0) == "0 of 7 days written")
    }

    // MARK: Health

    /// Health is read only when this iPhone has it and the "Your day" card is on, and only on a Sunday: one sleep read
    /// over the nights that end on Monday … Sunday and one workout read over the week. Nothing is ever asked.
    @Test func healthOnlyWithTheCardOn() async throws {
        let journal = try await journal()
        defer { journal.cleanUp() }
        let nights = (14...20).map { Self.night(endingOn: $0, hours: 8) }
        let runs = [Self.run("monday", 14, 7), Self.run("sunday-late", 21, 4), Self.run("next-week", 21, 6)]
        func review(_ health: (any HealthReading)?, on: Bool, today: String = Self.sunday) -> WeekReviewModel {
            WeekReviewModel(
                repository: journal.repository, health: health, choiceOn: on, today: today, timeZone: Self.zone)
        }

        let health = FakeHealth(sleep: nights, workouts: runs)
        let off = review(health, on: false)
        await off.load()
        #expect(off.facts != nil)
        #expect(off.sleepAverage == nil && off.healthWorkouts == nil)
        #expect(health.recorded == FakeHealth.Calls())

        let unavailable = FakeHealth(available: false, sleep: nights, workouts: runs)
        let none = review(unavailable, on: true)
        await none.load()
        #expect(none.facts != nil && none.sleepAverage == nil && none.healthWorkouts == nil)
        #expect(unavailable.recorded == FakeHealth.Calls())
        let noReader = review(nil, on: true)
        await noReader.load()
        #expect(noReader.facts != nil && noReader.sleepAverage == nil && noReader.healthWorkouts == nil)

        let saturday = review(health, on: true, today: "2026-12-19")
        await saturday.load()
        #expect(saturday.facts == nil && saturday.sleepAverage == nil && saturday.healthWorkouts == nil)
        #expect(health.recorded == FakeHealth.Calls())

        let on = review(health, on: true)
        await on.load()
        #expect(on.sleepAverage == TimeInterval(8 * 3600))
        // The week's journal days run to 05:00 on Monday: the run at 04:00 counts, the one at 06:00 does not.
        #expect(on.healthWorkouts == 2)
        let first = try #require(SleepNights.window(endingOn: "2026-12-14", timeZone: Self.zone))
        let last = try #require(SleepNights.window(endingOn: Self.sunday, timeZone: Self.zone))
        #expect(health.recorded.sleep == [DateInterval(start: first.start, end: last.end)])
        #expect(health.recorded.workouts == [try #require(DayWindows.week(endingOn: Self.sunday, timeZone: Self.zone))])
        #expect(health.recorded.other == 0)
    }

    /// The sleep average is the mean time asleep of the week's nights with data, with at least 3 nights; a night that
    /// ends on the Sunday before is not the week's. A Health error leaves its part out, never the other one.
    @Test func sleepAverageNeedsThreeNights() async throws {
        let journal = try await journal()
        defer { journal.cleanUp() }
        func load(_ health: FakeHealth) async -> WeekReviewModel {
            let review = WeekReviewModel(
                repository: journal.repository, health: health, choiceOn: true, today: Self.sunday,
                timeZone: Self.zone)
            await review.load()
            return review
        }
        let before = Self.night(endingOn: 13, hours: 10)
        let two = [before, Self.night(endingOn: 14, hours: 8), Self.night(endingOn: 16, hours: 7)]
        #expect(await load(FakeHealth(sleep: two)).sleepAverage == nil)
        let three = two + [Self.night(endingOn: 20, hours: 6)]
        let review = await load(FakeHealth(sleep: three))
        #expect(review.sleepAverage == TimeInterval(7 * 3600))
        #expect(review.healthWorkouts == 0)

        let sleepFails = await load(FakeHealth(sleep: nil, workouts: [Self.run("tuesday", 15, 7)]))
        #expect(sleepFails.sleepAverage == nil)
        #expect(sleepFails.healthWorkouts == 1)
        let workoutsFail = await load(FakeHealth(sleep: three, workouts: nil))
        #expect(workoutsFail.sleepAverage == TimeInterval(7 * 3600))
        #expect(workoutsFail.healthWorkouts == nil)
    }

    // MARK: The review entry

    /// "Write the weekly review" opens a new entry on the Sunday, titled and filled from the week in review, as the open
    /// editor; nothing is saved. Health's lines go in only while the "Your day" card is still on.
    @Test func reviewOpensPrefilled() async throws {
        var rig = try Rig()
        rig.config.yourDay = .on
        let nights = (14...20).map { Self.night(endingOn: $0, hours: 8, in: .current) }
        let health = FakeHealth(
            sleep: nights, workouts: [Self.run("a", 15, 7, in: .current), Self.run("b", 17, 7, in: .current)])
        let wall = WallClock(Self.local(20, 21))
        let model = rig.model(wall: wall, health: health)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let park = Place(name: "Park", latitude: -23.56, longitude: -46.69, source: .search)
        _ = try await repository.save(
            entry("2026-12-15", extras: [Extra(kind: "mood", text: "Calm"), Extra(kind: "workout", text: "Run")],
                places: [park]), original: nil)
        _ = try await repository.save(entry("2026-12-19", extras: [Extra(kind: "mood", text: "Happy, Calm")]), original: nil)
        let review = try #require(model.weekReview)
        await review.load()
        let facts = try #require(review.facts)
        #expect(review.sleepAverage == TimeInterval(8 * 3600) && review.healthWorkouts == 2)
        let stored = repository.entries

        let draft = try #require(model.openReview(day: Self.sunday))
        #expect(draft.title == WeekReview.title(facts, locale: .current))
        #expect(
            draft.text == WeekReview.body(facts, sleepAverage: review.sleepAverage, healthWorkouts: review.healthWorkouts))
        #expect(draft.text.hasPrefix("- Days written: 2 of 7\n- Moods: Calm, Happy\n- Sleep: 8 h a night on average"))
        #expect(EntryDay.string(from: draft.day) == Self.sunday)
        #expect(model.isOpenInEditor(draft.entryID))
        #expect(repository.entries == stored)
        model.editorClosed(draft)

        // The card was turned off since the read: Health's lines stay out.
        model.yourDayChoice = .off
        let off = try #require(model.openReview(day: Self.sunday))
        #expect(off.text == WeekReview.body(facts, sleepAverage: nil, healthWorkouts: nil))
        model.editorClosed(off)

        // Not a Sunday, a Sunday after today, or a locked journal: no review entry.
        #expect(model.openReview(day: "2026-12-19") == nil)
        #expect(model.openReview(day: "2026-12-27") == nil)
        #expect(repository.entries == stored)
        model.lockNow()
        #expect(model.openReview(day: Self.sunday) == nil)
    }

    /// The review's title and body, like a starting body, are nothing to keep until the user changes something: Done is
    /// off, Cancel closes without asking, and nothing saves it (leaving the app, the iPhone's lock). A change makes it an
    /// entry like any other, saved with the review's title. The Template menu is not offered: the review is its own.
    @Test func untouchedReviewIsNeverKept() async throws {
        let rig = try Rig()
        let wall = WallClock(Self.local(20, 21))
        let model = rig.model(wall: wall)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        await model.weekReview?.load()

        let draft = try #require(model.openReview(day: Self.sunday))
        let title = draft.title
        #expect(title.hasPrefix("Week in review, "))
        #expect(!draft.canFinish)
        #expect(!draft.hasUnsavedChanges)
        #expect(!draft.hasChangesToKeep)
        #expect(draft.cancel() == .close)
        #expect(!draft.canApplyTemplate)
        #expect(model.saveOpenDraft() == nil)
        await draft.appPhaseChanged(.background)
        #expect(await draft.finish() == .ignored)
        #expect(repository.entries.isEmpty)
        // The iPhone locks: nothing to save, so the journal locks at once.
        model.deviceWillLock()
        #expect(model.pendingLock == nil)
        #expect(model.screen == .locked)
        #expect(repository.entries.isEmpty)

        await model.unlock()
        await model.syncTask?.value
        let reopened = try #require(model.repository)
        let next = try #require(model.openReview(day: Self.sunday))
        // A title the user changed is something to keep; back to the review's title, it is not.
        next.title = "My week"
        #expect(next.canFinish && next.hasChangesToKeep && next.cancel() == .askToDiscard)
        next.title = title
        #expect(!next.canFinish && !next.hasChangesToKeep && next.cancel() == .close)
        // Typed text: Done saves it with the review's title, on the Sunday.
        next.text = next.text.replacingOccurrences(of: "**Best moment**\n- ", with: "**Best moment**\n- Snow")
        #expect(next.canFinish && next.hasChangesToKeep)
        #expect(await next.finish() == .saved)
        #expect(reopened.entries.map(\.title) == [title])
        #expect(reopened.entries.map(\.day) == [Self.sunday])
    }

    // MARK: Lock

    /// The lock clears the week in review (also for a page that still holds it) and drops it: a Health read that ends
    /// after the lock stores nothing, and the old model reads nothing more. The next unlock makes a new one.
    @Test func lockDropsReview() async throws {
        var rig = try Rig()
        rig.config.yourDay = .on
        let nights = (14...20).map { Self.night(endingOn: $0, hours: 8, in: .current) }
        let health = FakeHealth(sleep: nights, workouts: [Self.run("a", 15, 7, in: .current)])
        let wall = WallClock(Self.local(20, 21))
        let model = rig.model(wall: wall, health: health)
        await model.unlock()
        await model.syncTask?.value
        _ = try await model.repository?.save(entry("2026-12-15"), original: nil)
        let review = try #require(model.weekReview)
        await review.load()
        #expect(review.facts?.daysWritten == 1)
        #expect(review.sleepAverage == TimeInterval(8 * 3600) && review.healthWorkouts == 1)

        // A read that runs when the journal locks.
        let gates = health.holdNextSleepRead()
        let late = Task { await review.load() }
        await gates.arrived.wait()
        model.lockNow()
        #expect(model.weekReview == nil)
        #expect(review.facts == nil && review.sleepAverage == nil && review.healthWorkouts == nil)
        gates.release.open()
        await late.value
        #expect(review.facts == nil && review.sleepAverage == nil && review.healthWorkouts == nil)

        // The page that still holds it reads nothing more.
        let calls = health.recorded
        await review.load()
        #expect(health.recorded == calls)
        #expect(review.facts == nil && review.sleepAverage == nil && review.healthWorkouts == nil)
        model.refreshWeekReview()
        #expect(model.weekReview == nil)

        await model.unlock()
        let next = try #require(model.weekReview)
        #expect(next !== review)
        await next.load()
        #expect(next.facts?.daysWritten == 1)
    }

    /// The calendar page goes away while Health is read (its `.task` is cancelled): the cancelled read stores nothing,
    /// so the last values stay for the next time the page shows.
    @Test func cancelledLoadKeepsTheLastValues() async throws {
        let journal = try await journal()
        defer { journal.cleanUp() }
        let nights = (14...20).map { Self.night(endingOn: $0, hours: 8) }
        let health = FakeHealth(sleep: nights, workouts: [Self.run("monday", 14, 7)])
        let review = WeekReviewModel(
            repository: journal.repository, health: health, choiceOn: true, today: Self.sunday, timeZone: Self.zone)
        await review.load()
        #expect(review.sleepAverage == TimeInterval(8 * 3600) && review.healthWorkouts == 1)

        let gates = health.holdNextSleepRead()
        let page = Task { await review.load() }
        await gates.arrived.wait()
        page.cancel()
        gates.release.open()
        await page.value
        #expect(health.recorded.sleep.count == 2)
        #expect(review.sleepAverage == TimeInterval(8 * 3600))
        #expect(review.healthWorkouts == 1)
        #expect(review.facts != nil)
    }

    /// The "Your day" choice changed while the journal is open: the calendar's refresh makes the model again, so Health
    /// is read only while the card is on.
    @Test func choiceChangeMakesTheReviewAgain() async throws {
        var rig = try Rig()
        rig.config.yourDay = .on
        let health = FakeHealth(sleep: (14...20).map { Self.night(endingOn: $0, hours: 8, in: .current) })
        let model = rig.model(wall: WallClock(Self.local(20, 21)), health: health)
        await model.unlock()
        await model.syncTask?.value
        let on = try #require(model.weekReview)
        #expect(on.choiceOn)
        model.yourDayChoice = .off
        model.refreshWeekReview()
        let off = try #require(model.weekReview)
        #expect(off !== on && !off.choiceOn)
        let calls = health.recorded
        await off.load()
        #expect(health.recorded == calls)
        #expect(off.sleepAverage == nil)
    }
}
