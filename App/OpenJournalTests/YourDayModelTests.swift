import Foundation
import Observation
import OpenJournalCore
import Synchronization
import Testing
@testable import OpenJournal

/// The "Your day" card's model: it asks nothing before "Show my day", asks Health and the calendar once, reads the
/// journal day only while the card is open, drops an older load after a day change or the lock, and keeps only its two
/// flags in UserDefaults. Only fakes and the demo sources: never the iPhone's Health, calendars or photos.
@MainActor
struct YourDayModelTests {
    private static let zone = TimeZone(identifier: "America/Sao_Paulo")!
    private static let day = "2026-12-19"
    private static let british = Locale(identifier: "en_GB")

    /// `hour:minute` on `day` December 2026 on the São Paulo clock.
    private static func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let date = calendar.date(
            from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))
        else { preconditionFailure("not a time") }
        return date
    }

    private static let lunch = EventFact(
        id: "lunch", title: "Lunch with Ana", start: at(19, 12, 30), end: at(19, 13, 30), isAllDay: false)
    private static let dentist = EventFact(
        id: "dentist", title: "Dentist", start: at(19, 17), end: at(19, 17, 45), isAllDay: false)

    /// The stress tile of a day whose Health has no HRV.
    private static let noStress = "Stress: not enough Watch data yet"

    private static let parks = [
        PhotoPlace(
            place: Place(
                name: "Ibirapuera Park", address: "São Paulo", latitude: -23.5874, longitude: -46.6576, source: .photo),
            first: at(19, 10, 20), last: at(19, 11, 40), count: 4),
        PhotoPlace(
            place: Place(
                name: "Vila Madalena", address: "São Paulo", latitude: -23.5560, longitude: -46.6916, source: .photo),
            first: at(19, 15), last: at(19, 15, 30), count: 2),
    ]

    // MARK: Fakes

    /// Counts the access calls and every read, and forwards them to `inner`.
    private final class CountingHealth: HealthReading {
        struct Calls: Equatable {
            var needsRequest = 0
            var requestAccess = 0
            var reads = 0
        }

        private let inner: any HealthReading
        private let counts = Mutex(Calls())

        init(_ inner: any HealthReading) { self.inner = inner }

        var calls: Calls { counts.withLock { $0 } }

        var isAvailable: Bool { inner.isAvailable }

        func needsRequest() async -> Bool {
            counts.withLock { $0.needsRequest += 1 }
            return await inner.needsRequest()
        }

        func requestAccess() async {
            counts.withLock { $0.requestAccess += 1 }
            await inner.requestAccess()
        }

        func sleepSamples(in interval: DateInterval) async throws -> [SleepSample] {
            counts.withLock { $0.reads += 1 }
            return try await inner.sleepSamples(in: interval)
        }

        func dailyAverages(_ metric: HeartMetric, from start: Date, days: Int, timeZone: TimeZone) async throws
            -> [String: Double]
        {
            counts.withLock { $0.reads += 1 }
            return try await inner.dailyAverages(metric, from: start, days: days, timeZone: timeZone)
        }

        func total(_ metric: MovementMetric, in interval: DateInterval) async throws -> Double? {
            counts.withLock { $0.reads += 1 }
            return try await inner.total(metric, in: interval)
        }

        func workouts(in interval: DateInterval) async throws -> [WorkoutFact] {
            counts.withLock { $0.reads += 1 }
            return try await inner.workouts(in: interval)
        }

        func stateOfMind(in interval: DateInterval) async throws -> MoodCheckIn? {
            counts.withLock { $0.reads += 1 }
            return try await inner.stateOfMind(in: interval)
        }

        func samples(_ metric: SampleMetric, in interval: DateInterval) async throws -> [(date: Date, value: Double)] {
            counts.withLock { $0.reads += 1 }
            return try await inner.samples(metric, in: interval)
        }
    }

    /// The steps of each journal day and nothing else. The steps of `heldDay` (of every day when nil) wait until
    /// `gate` opens. Records the days whose steps were asked. With `askGate`, it needs an access request until one is
    /// answered, and each request waits until `askGate` opens (as the Health sheet: asked again before the user
    /// answers, it shows again).
    private final class StepsHealth: HealthReading {
        private let steps: [String: Double]
        private let zone: TimeZone
        private let gate: TestGate?
        private let heldDay: String?
        private let askGate: TestGate?
        private let asked = Mutex<[String]>([])
        private let requests = Mutex(0)
        private let answered = Mutex(false)
        let isAvailable: Bool

        init(
            steps: [String: Double], zone: TimeZone, gate: TestGate? = nil, heldDay: String? = nil,
            askGate: TestGate? = nil, isAvailable: Bool = true
        ) {
            self.steps = steps
            self.zone = zone
            self.gate = gate
            self.heldDay = heldDay
            self.askGate = askGate
            self.isAvailable = isAvailable
        }

        var askedDays: [String] { asked.withLock { $0 } }
        var requestCount: Int { requests.withLock { $0 } }

        func needsRequest() async -> Bool { askGate != nil && !answered.withLock { $0 } }

        func requestAccess() async {
            requests.withLock { $0 += 1 }
            await askGate?.wait()
            answered.withLock { $0 = true }
        }

        func sleepSamples(in interval: DateInterval) async throws -> [SleepSample] { [] }

        func dailyAverages(_ metric: HeartMetric, from start: Date, days: Int, timeZone: TimeZone) async throws
            -> [String: Double]
        { [:] }

        func total(_ metric: MovementMetric, in interval: DateInterval) async throws -> Double? {
            guard metric == .steps else { return nil }
            let day = EntryDay.journalDay(for: interval.start, timeZone: zone)
            asked.withLock { $0.append(day) }
            if let gate, heldDay == nil || heldDay == day { await gate.wait() }
            return steps[day]
        }

        func workouts(in interval: DateInterval) async throws -> [WorkoutFact] { [] }

        func stateOfMind(in interval: DateInterval) async throws -> MoodCheckIn? { nil }

        func samples(_ metric: SampleMetric, in interval: DateInterval) async throws -> [(date: Date, value: Double)] {
            []
        }
    }

    /// `access` until the request, `afterRequest` after it. Counts the calls and records every window read.
    private final class FakeCalendar: CalendarReading {
        struct Calls: Equatable {
            var access = 0
            var requestAccess = 0
            var windows: [DateInterval] = []
        }

        private struct State {
            var access: CalendarAccess
            var calls = Calls()
        }

        private let state: Mutex<State>
        private let afterRequest: CalendarAccess
        private let list: [EventFact]

        init(access: CalendarAccess, afterRequest: CalendarAccess = .allowed, events: [EventFact] = []) {
            state = Mutex(State(access: access))
            self.afterRequest = afterRequest
            list = events
        }

        var calls: Calls { state.withLock { $0.calls } }

        func access() -> CalendarAccess {
            state.withLock { state in
                state.calls.access += 1
                return state.access
            }
        }

        func requestAccess() async -> CalendarAccess {
            state.withLock { state in
                state.calls.requestAccess += 1
                state.access = afterRequest
                return state.access
            }
        }

        func events(in interval: DateInterval) async -> [EventFact] {
            state.withLock { $0.calls.windows.append(interval) }
            return list
        }
    }

    /// Answers `list` for every day, after `gate` opens. Records the days asked.
    private final class FakePlaces: DayPlaceFinding {
        private let list: [PhotoPlace]
        private let gate: TestGate?
        private let asked = Mutex<[String]>([])

        init(_ list: [PhotoPlace], gate: TestGate? = nil) {
            self.list = list
            self.gate = gate
        }

        var askedDays: [String] { asked.withLock { $0 } }

        func places(onDay day: String) async -> [PhotoPlace] {
            asked.withLock { $0.append(day) }
            await gate?.wait()
            return list
        }
    }

    /// A defaults suite of its own for each test.
    private struct Suite {
        let name = "YourDayModelTests-\(UUID().uuidString)"

        var defaults: UserDefaults { UserDefaults(suiteName: name) ?? .standard }

        func config(_ choice: YourDayChoice? = nil) -> AppConfig {
            var config = AppConfig(defaults: defaults)
            if let choice { config.yourDay = choice }
            return config
        }

        func cleanUp() { UserDefaults().removePersistentDomain(forName: name) }
    }

    private static func make(
        _ config: AppConfig, day: String = Self.day, today: String = Self.day, health: (any HealthReading)?,
        calendar: (any CalendarReading)?, places: (any DayPlaceFinding)?, timeZone: TimeZone = Self.zone
    ) -> YourDayModel {
        YourDayModel(
            day: day, today: today, config: config, health: health, calendar: calendar, places: places,
            timeZone: timeZone, locale: british)
    }

    /// True once `condition` holds (it is checked for about two seconds).
    private static func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    // MARK: Tests

    /// The choice is not asked until the user picks; a stored value that is not a choice reads as not asked. The card
    /// starts expanded.
    @Test func flagDefaults() {
        let suite = Suite()
        defer { suite.cleanUp() }
        var config = suite.config()
        #expect(config.yourDay == .notAsked)
        #expect(config.yourDayExpanded)
        suite.defaults.set("maybe", forKey: "oj.yourDay")
        #expect(config.yourDay == .notAsked)
        config.yourDay = .off
        config.yourDayExpanded = false
        #expect(suite.config().yourDay == .off)
        #expect(!suite.config().yourDayExpanded)
    }

    /// Before "Show my day" the card shows its intro: no access is asked and nothing is read, also when the view
    /// loads it.
    @Test func introAsksNothing() async {
        let suite = Suite()
        defer { suite.cleanUp() }
        let health = CountingHealth(DemoHealth())
        let calendar = FakeCalendar(access: .notAsked, events: [Self.lunch])
        let places = FakePlaces(Self.parks)
        let model = Self.make(suite.config(), health: health, calendar: calendar, places: places)
        #expect(model.phase == .intro)
        #expect(model.isExpanded)

        await model.load()
        #expect(model.phase == .intro)
        // "Not now" turns the card off; still nothing is asked or read.
        model.notNow()
        #expect(suite.config().yourDay == .off)
        await model.load()

        #expect(health.calls == CountingHealth.Calls())
        #expect(calendar.calls == FakeCalendar.Calls())
        #expect(places.askedDays.isEmpty)
        #expect(model.items.isEmpty && model.places.isEmpty && model.prompts.isEmpty && model.notes.isEmpty)
    }

    /// "Show my day" turns the card on, asks Health and the calendar once, and shows the day. A second load asks
    /// nothing again.
    @Test func showMyDayAsksOnceAndLoads() async {
        let suite = Suite()
        defer { suite.cleanUp() }
        let health = CountingHealth(DemoHealth())
        let calendar = FakeCalendar(access: .notAsked, events: [Self.dentist, Self.lunch])
        let places = FakePlaces(Self.parks)
        // The demo Health answers on this iPhone's clock.
        let model = Self.make(suite.config(), health: health, calendar: calendar, places: places, timeZone: .current)

        await model.showMyDay()
        #expect(suite.config().yourDay == .on)
        #expect(health.calls.requestAccess == 1)
        #expect(calendar.calls.requestAccess == 1)
        // The demo Health's stress estimate shows where the heart tile was, and its mood ("Calm · Work") after it.
        #expect(
            model.items.map(\.id)
                == ["sleep", "stress", "mood", "steps", "workout-demo-run", "event-lunch", "event-dentist"])
        #expect(model.items.first { $0.id == "mood" }?.extra == Extra(kind: "mood", text: "Calm · Work"))
        #expect(model.places == Self.parks)
        #expect(
            model.prompts == [
                "You slept 6 h 5 min, less than usual. How did the day feel?",
                "Your stress looks elevated today. What weighed on you?",
                "3 workouts this week. How was today's run?",
            ])
        #expect(model.notes.isEmpty)
        #expect(model.phase == .ready)
        #expect(places.askedDays == [Self.day])

        await model.load()
        #expect(health.calls.requestAccess == 1)
        #expect(calendar.calls.requestAccess == 1)
        #expect(model.items.count == 7)
        #expect(model.phase == .ready)
    }

    /// A collapsed card reads nothing, and the state is remembered for the next card.
    @Test func collapsedReadsNothing() async {
        let suite = Suite()
        defer { suite.cleanUp() }
        let health = CountingHealth(DemoHealth())
        let calendar = FakeCalendar(access: .notAsked, events: [Self.lunch])
        let places = FakePlaces(Self.parks)
        let model = Self.make(suite.config(.on), health: health, calendar: calendar, places: places)
        #expect(model.phase == .loading)
        #expect(model.isExpanded)

        model.isExpanded = false
        #expect(!suite.config().yourDayExpanded)
        await model.load()
        #expect(health.calls == CountingHealth.Calls())
        #expect(calendar.calls == FakeCalendar.Calls())
        #expect(places.askedDays.isEmpty)
        #expect(model.items.isEmpty)

        let next = Self.make(suite.config(), health: health, calendar: calendar, places: places)
        #expect(!next.isExpanded)
    }

    /// A denied calendar shows one note and reads no events; Health with no data for the day shows one note (and the
    /// stress tile says why it has no level); no Health on this iPhone shows none.
    @Test func notesForDeniedCalendarAndNoHealth() async {
        let suite = Suite()
        defer { suite.cleanUp() }
        let denied = FakeCalendar(access: .denied, events: [Self.lunch])
        let empty = StepsHealth(steps: [:], zone: Self.zone)
        let model = Self.make(suite.config(.on), health: empty, calendar: denied, places: nil)
        await model.load()
        #expect(model.notes == [.calendarOff, .noHealthData])
        #expect(denied.calls.windows.isEmpty)
        #expect(denied.calls.requestAccess == 0)
        #expect(model.items.map(\.title) == [Self.noStress])
        #expect(model.phase == .ready)

        let noHealth = Self.make(
            suite.config(), health: nil, calendar: FakeCalendar(access: .allowed, events: [Self.lunch]), places: nil)
        await noHealth.load()
        #expect(noHealth.notes.isEmpty)
        #expect(noHealth.items.map(\.id) == ["event-lunch"])

        let unavailable = StepsHealth(steps: [Self.day: 2_000], zone: Self.zone, isAvailable: false)
        let iPad = Self.make(suite.config(), health: unavailable, calendar: nil, places: nil)
        await iPad.load()
        #expect(iPad.notes.isEmpty)
        #expect(unavailable.askedDays.isEmpty)
        #expect(iPad.items.isEmpty)
    }

    /// The events are those of the journal day: 05:00 to 05:00 the next morning.
    @Test func eventsAskJournalDayWindow() async {
        let suite = Suite()
        defer { suite.cleanUp() }
        let calendar = FakeCalendar(access: .allowed)
        let model = Self.make(suite.config(.on), health: nil, calendar: calendar, places: nil)
        await model.load()
        #expect(calendar.calls.windows == [DateInterval(start: Self.at(19, 5), end: Self.at(20, 5))])
        #expect(calendar.calls.requestAccess == 0)
    }

    /// A day change drops the shown day and loads the new one; the older load that ends later shows nothing.
    @Test func dayChangeDropsOlderLoad() async throws {
        let suite = Suite()
        defer { suite.cleanUp() }
        let gate = TestGate()
        let health = StepsHealth(
            steps: ["2026-12-18": 1_000, "2026-12-19": 2_000], zone: Self.zone, gate: gate, heldDay: "2026-12-18")
        let model = Self.make(suite.config(.on), day: "2026-12-18", health: health, calendar: nil, places: nil)

        let first = Task { await model.load() }
        try #require(await Self.eventually { health.askedDays.contains("2026-12-18") })
        await model.setDay("2026-12-19")
        #expect(model.day == "2026-12-19")
        #expect(model.items.map(\.title) == [Self.noStress, "2,000 steps"])
        #expect(model.phase == .ready)

        gate.open()
        await first.value
        #expect(model.items.map(\.title) == [Self.noStress, "2,000 steps"])
        #expect(model.phase == .ready)

        // The same day again does nothing.
        let asked = health.askedDays
        await model.setDay("2026-12-19")
        #expect(health.askedDays == asked)
        #expect(model.items.map(\.title) == [Self.noStress, "2,000 steps"])
    }

    /// The lock clears the card: everything goes, a load that ends later stores nothing, and no load reads again.
    @Test func clearDropsFactsAndLateLoad() async throws {
        let suite = Suite()
        defer { suite.cleanUp() }
        let gate = TestGate()
        let health = StepsHealth(steps: [Self.day: 2_000], zone: Self.zone, gate: gate)
        let calendar = FakeCalendar(access: .allowed, events: [Self.lunch])
        let places = FakePlaces(Self.parks, gate: gate)
        let model = Self.make(suite.config(.on), health: health, calendar: calendar, places: places)

        let loading = Task { await model.load() }
        try #require(await Self.eventually { !health.askedDays.isEmpty && !places.askedDays.isEmpty })
        model.clear()
        #expect(model.phase == .cleared)

        gate.open()
        await loading.value
        #expect(model.items.isEmpty)
        #expect(model.places.isEmpty)
        #expect(model.prompts.isEmpty)
        #expect(model.notes.isEmpty)
        #expect(model.phase == .cleared)

        await model.load()
        await model.setDay("2026-12-18")
        #expect(health.askedDays == [Self.day])
        #expect(places.askedDays == [Self.day])
        #expect(calendar.calls.windows.count == 1)
        #expect(model.items.isEmpty)
        #expect(model.phase == .cleared)
    }

    /// The lock while the Health sheet shows: no calendar sheet follows, and nothing is read.
    @Test func clearDuringTheHealthAskAsksNothingMore() async throws {
        let suite = Suite()
        defer { suite.cleanUp() }
        let ask = TestGate()
        let health = StepsHealth(steps: [Self.day: 2_000], zone: Self.zone, askGate: ask)
        let calendar = FakeCalendar(access: .notAsked, events: [Self.lunch])
        let places = FakePlaces(Self.parks)
        let model = Self.make(suite.config(), health: health, calendar: calendar, places: places)

        let showing = Task { await model.showMyDay() }
        try #require(await Self.eventually { health.requestCount == 1 })
        model.clear()
        ask.open()
        await showing.value
        #expect(calendar.calls == FakeCalendar.Calls())
        #expect(health.askedDays.isEmpty)
        #expect(places.askedDays.isEmpty)
        #expect(model.phase == .cleared)
        #expect(model.items.isEmpty)
    }

    /// A second load of the same day while the first waits for the Health sheet joins that load: one Health sheet, one
    /// calendar sheet, and one read of each part.
    @Test func concurrentLoadsAskOnce() async throws {
        let suite = Suite()
        defer { suite.cleanUp() }
        let ask = TestGate()
        let health = StepsHealth(steps: [Self.day: 2_000], zone: Self.zone, askGate: ask)
        let calendar = FakeCalendar(access: .notAsked, events: [Self.lunch])
        let places = FakePlaces(Self.parks)
        let model = Self.make(suite.config(.on), health: health, calendar: calendar, places: places)

        let first = Task { await model.load() }
        try #require(await Self.eventually { health.requestCount == 1 })
        let second = Task { await model.load() }
        // Time for the second load to ask again (it must not).
        try await Task.sleep(for: .milliseconds(200))
        #expect(health.requestCount == 1)
        ask.open()
        await first.value
        await second.value

        #expect(health.requestCount == 1)
        #expect(calendar.calls.requestAccess == 1)
        #expect(calendar.calls.windows.count == 1)
        #expect(health.askedDays == [Self.day])
        #expect(places.askedDays == [Self.day])
        #expect(model.items.map(\.title) == [Self.noStress, "2,000 steps", "Lunch with Ana"])
        #expect(model.places == Self.parks)
        #expect(model.phase == .ready)
    }

    /// A cancelled load (its editor closed) asks nothing more and shows nothing more: no calendar sheet after the
    /// Health sheet, no tiles, places or notes (an empty answer of a cancelled Health read is not "No Health data"),
    /// and the phase stays `.loading`. The next load starts again.
    @Test func cancelledLoadStopsQuietly() async throws {
        let suite = Suite()
        defer { suite.cleanUp() }

        // Cancelled while the Health sheet shows.
        let ask = TestGate()
        let health = StepsHealth(steps: [Self.day: 2_000], zone: Self.zone, askGate: ask)
        let calendar = FakeCalendar(access: .notAsked, events: [Self.lunch])
        let places = FakePlaces(Self.parks)
        let model = Self.make(suite.config(.on), health: health, calendar: calendar, places: places)
        let asking = Task { await model.load() }
        try #require(await Self.eventually { health.requestCount == 1 })
        asking.cancel()
        ask.open()
        await asking.value
        #expect(calendar.calls == FakeCalendar.Calls())
        #expect(health.askedDays.isEmpty)
        #expect(places.askedDays.isEmpty)
        #expect(model.phase == .loading)
        #expect(model.items.isEmpty && model.places.isEmpty && model.prompts.isEmpty && model.notes.isEmpty)

        await model.load()
        #expect(health.requestCount == 1)
        #expect(calendar.calls.requestAccess == 1)
        #expect(model.items.map(\.title) == [Self.noStress, "2,000 steps", "Lunch with Ana"])
        #expect(model.phase == .ready)

        // Cancelled while it reads: Health has nothing, and the places end after the cancel.
        let gate = TestGate()
        let held = StepsHealth(steps: [:], zone: Self.zone, gate: gate)
        let heldPlaces = FakePlaces(Self.parks, gate: gate)
        let reading = Self.make(suite.config(), health: held, calendar: nil, places: heldPlaces)
        let task = Task { await reading.load() }
        try #require(await Self.eventually { !held.askedDays.isEmpty && !heldPlaces.askedDays.isEmpty })
        task.cancel()
        gate.open()
        await task.value
        #expect(reading.notes.isEmpty)
        #expect(reading.places.isEmpty)
        #expect(reading.items.isEmpty && reading.prompts.isEmpty)
        #expect(reading.phase == .loading)

        await reading.load()
        #expect(held.askedDays == [Self.day, Self.day])
        #expect(reading.notes == [.noHealthData])
        #expect(reading.places == Self.parks)
        #expect(reading.phase == .ready)
    }

    /// The demo Health has 30 days of HRV, resting heart rate, sleep, wrist temperature and breathing rate: the demo
    /// day's estimate is "Elevated", with all five reasons, and the card shows it in the stress tile.
    @Test func demoDayIsElevated() async throws {
        let read = await HealthDayLoader.load(day: Self.day, reader: DemoHealth(), timeZone: .current)
        guard case .level(let level, let factors, _, _)? = read.stress else {
            Issue.record("no level: \(String(describing: read.stress))")
            return
        }
        #expect(level == .elevated)
        #expect(factors.map(\.kind) == [.hrv, .resting, .sleep, .wristTemperature, .breathing])

        let suite = Suite()
        defer { suite.cleanUp() }
        let model = Self.make(suite.config(.on), health: DemoHealth(), calendar: nil, places: nil, timeZone: .current)
        await model.load()
        let item = try #require(model.items.first { $0.id == "stress" })
        #expect(item.title == "Stress: Elevated")
        #expect(item.detail == "HRV 12% below your normal")
        #expect(
            item.extra
                == Extra(kind: "stress", text: "Elevated · HRV \u{2212}12% · resting HR +3 bpm · sleep 6 h 5 min"))
        #expect(item.accessibilityText == "Stress: Elevated, an estimate")
    }

    /// The card's choice changes with "Not now" and "Show my day" (the view observes it), and stays in step with the
    /// stored flag.
    @Test func choiceFollowsTheButtons() async {
        let suite = Suite()
        defer { suite.cleanUp() }
        let model = Self.make(suite.config(), health: nil, calendar: nil, places: nil)
        #expect(model.choice == .notAsked)

        let changed = Changed()
        withObservationTracking { _ = model.choice } onChange: { changed.set() }
        model.notNow()
        #expect(changed.value)
        #expect(model.choice == .off)
        #expect(suite.config().yourDay == .off)

        let shown = Changed()
        withObservationTracking { _ = model.choice } onChange: { shown.set() }
        await model.showMyDay()
        #expect(shown.value)
        #expect(model.choice == .on)
        #expect(suite.config().yourDay == .on)
        #expect(Self.make(suite.config(), health: nil, calendar: nil, places: nil).choice == .on)
    }

    /// Set by an observation's change handler.
    private final class Changed: Sendable {
        private let flag = Mutex(false)
        var value: Bool { flag.withLock { $0 } }
        func set() { flag.withLock { $0 = true } }
    }

    /// The card writes its two flags to UserDefaults and nothing else.
    @Test func onlyTwoFlagsInDefaults() async {
        let suite = Suite()
        defer { suite.cleanUp() }
        let defaults = suite.defaults
        let before = Set(defaults.dictionaryRepresentation().keys)
        let model = Self.make(
            suite.config(), health: DemoHealth(), calendar: FakeCalendar(access: .notAsked, events: [Self.lunch]),
            places: FakePlaces(Self.parks), timeZone: .current)

        await model.showMyDay()
        await model.load()
        model.isExpanded = false
        #expect(!model.items.isEmpty)

        let added = Set(defaults.dictionaryRepresentation().keys).subtracting(before)
        #expect(added.isSubset(of: ["oj.yourDay", "oj.yourDayExpanded"]))
        #expect(defaults.string(forKey: "oj.yourDay") == "on")
        #expect(defaults.object(forKey: "oj.yourDayExpanded") as? Bool == false)
    }
}
