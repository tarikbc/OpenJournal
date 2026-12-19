import Foundation
import Testing

@testable import OpenJournalCore

@Suite struct DayItemsTests {
    private let tz = TimeZone(identifier: "America/Sao_Paulo")!
    private let gb = Locale(identifier: "en_GB")

    private func at(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = tz
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    private func items(_ facts: DayFacts) -> [DayItem] {
        DayItems.items(facts, locale: gb, timeZone: tz)
    }

    private var sleepFact: SleepFact {
        SleepFact(
            night: SleepNight(
                asleep: 26_100, bedtime: at("2026-12-18 23:40"), wake: at("2026-12-19 07:05"),
                deep: 3_720, rem: 6_000, core: 16_380),
            trend: .lower)
    }

    @Test func journalDayWindows() {
        let window = DayWindows.journalDay("2026-12-19", timeZone: tz)
        #expect(window == DateInterval(start: at("2026-12-19 05:00"), end: at("2026-12-20 05:00")))
        #expect(DayWindows.week(endingOn: "2026-12-19", timeZone: tz)?.start == at("2026-12-13 05:00"))
        #expect(DayWindows.week(endingOn: "2026-12-19", timeZone: tz)?.end == at("2026-12-20 05:00"))
        #expect(DayWindows.journalDay("nope", timeZone: tz) == nil)
        #expect(
            DayWindows.calendarDay("2026-12-19", timeZone: tz)
                == DateInterval(start: at("2026-12-19 00:00"), end: at("2026-12-20 00:00")))
        #expect(DayWindows.calendarDay("nope", timeZone: tz) == nil)
    }

    @Test func textRules() {
        #expect(DayText.duration(26_100) == "7 h 15 min")
        #expect(DayText.duration(30) == "1 min")
        #expect(DayText.duration(3_600) == "1 h")
        #expect(DayText.duration(0) == nil)
        #expect(DayText.duration(-5) == nil)
        #expect(DayText.duration(.nan) == nil)
        let us = Locale(identifier: "en_US")
        let br = Locale(identifier: "pt_BR")
        #expect(DayText.count(8_432, locale: us) == "8,432")
        #expect(DayText.count(8_432, locale: br) == "8.432")
        #expect(DayText.distance(5_240, locale: Locale(identifier: "en")) == "5.2 km")
        #expect(DayText.distance(5_240, locale: br) == "5,2 km")
        #expect(DayText.distance(796, locale: Locale(identifier: "en")) == "800 m")
        #expect(DayText.distance(0, locale: Locale(identifier: "en")) == nil)
        #expect(DayText.distance(.infinity, locale: Locale(identifier: "en")) == nil)
        #expect(DayText.oneLine("Lunch\n with\tAna ") == "Lunch with Ana")
        #expect(DayText.time(at("2026-12-18 23:40"), locale: gb, timeZone: tz) == "23:40")
    }

    @Test func sleepItem() throws {
        let item = try #require(items(DayFacts(day: "2026-12-19", sleep: sleepFact)).first)
        #expect(item.id == "sleep")
        #expect(item.kind == .sleep)
        #expect(item.title == "7 h 15 min")
        #expect(item.detail == "23:40–07:05 · less than usual")
        #expect(
            item.extra?.text
                == "7 h 15 min asleep, less than usual · 23:40–07:05 · Deep 1 h 2 min · REM 1 h 40 min · Core 4 h 33 min")
        #expect(item.extra?.kind == "sleep")
        #expect(item.accessibilityText == "Sleep: 7 h 15 min asleep, less than usual, 23:40 to 07:05")
        #expect(item.bullet == nil)

        var plain = sleepFact
        plain.trend = nil
        plain.night.deep = nil
        plain.night.rem = 20
        plain.night.core = nil
        let other = try #require(items(DayFacts(day: "2026-12-19", sleep: plain)).first)
        #expect(other.detail == "23:40–07:05")
        #expect(other.extra?.text == "7 h 15 min asleep · 23:40–07:05")
        plain.trend = .higher
        let higher = try #require(items(DayFacts(day: "2026-12-19", sleep: plain)).first)
        #expect(higher.detail == "23:40–07:05 · more than usual")
    }

    @Test func stepsItems() throws {
        let steps = MovementFact(steps: 8_432, exerciseMinutes: 34, daylightMinutes: 70)
        let result = items(DayFacts(day: "2026-12-19", movement: steps))
        #expect(result.map(\.id) == ["steps"])
        let s = result[0]
        #expect(s.title == "8,432 steps")
        #expect(s.detail == "34 min exercise · 1 h 10 min in daylight")
        #expect(s.extra == Extra(kind: "steps", text: "8,432 steps · 34 min exercise · 1 h 10 min in daylight"))
        #expect(s.accessibilityText == "Movement: 8,432 steps · 34 min exercise · 1 h 10 min in daylight")

        let exercise = items(
            DayFacts(day: "d", movement: MovementFact(steps: 0, exerciseMinutes: 12, daylightMinutes: nil)))[0]
        #expect(exercise.title == "12 min exercise")
        #expect(exercise.detail == "Movement")
        let daylight = items(
            DayFacts(day: "d", movement: MovementFact(steps: nil, exerciseMinutes: nil, daylightMinutes: 45)))[0]
        #expect(daylight.title == "45 min in daylight")
    }

    /// An estimate with a level and three reasons (HRV first).
    private func elevated(_ level: StressLevel = .elevated) -> StressEstimate {
        .level(
            level,
            factors: [
                StressFactor(kind: .hrv, value: 41, usual: 52, z: 1.8, text: "HRV 21% below your normal"),
                StressFactor(kind: .resting, value: 64, usual: 58, z: 2, text: "resting heart rate +6 bpm"),
                StressFactor(
                    kind: .sleep, value: 18_600, usual: 22_200, z: 3, text: "slept 5 h 10 min, 1 h less than usual"),
            ],
            baselineFrom: "2026-11-19", baselineTo: "2026-12-18")
    }

    /// The stress estimate is one tile where the heart tile was (there is no heart tile any more): "Stress: <Level>",
    /// the first reason, and the extra "Add to entry" writes. It is one a day by kind: any stress extra counts as
    /// added, and a tap then removes every stress extra.
    @Test func stressItemReplacesHeart() throws {
        let result = items(
            DayFacts(
                day: "2026-12-19", sleep: sleepFact, stress: elevated(),
                movement: MovementFact(steps: 8_432, exerciseMinutes: nil, daylightMinutes: nil)))
        #expect(result.map(\.id) == ["sleep", "stress", "steps"])
        #expect(!result.contains { $0.id == "heart" || $0.extra?.kind == "heart" })
        let item = result[1]
        #expect(item.kind == .stress)
        #expect(item.title == "Stress: Elevated")
        #expect(item.detail == "HRV 21% below your normal")
        #expect(
            item.extra
                == Extra(kind: "stress", text: "Elevated · HRV \u{2212}21% · resting HR +6 bpm · sleep 5 h 10 min"))
        #expect(item.extra == StressModel.extra(elevated()))
        #expect(item.bullet == nil)
        #expect(item.accessibilityText == "Stress: Elevated, an estimate")

        for (level, title) in [(StressLevel.low, "Stress: Low"), (.normal, "Stress: Normal"), (.high, "Stress: High")] {
            let other = try #require(items(DayFacts(day: "d", stress: elevated(level))).first)
            #expect(other.title == title)
            #expect(other.extra?.text.hasPrefix("\(level.title) · ") == true)
        }

        let old = Extra(kind: "stress", text: "High · HRV \u{2212}30%")
        let sleep = Extra(kind: "sleep", text: "7 h asleep")
        let extra = try #require(item.extra)
        #expect(DayItems.isAdded(item, in: [old]))
        #expect(DayItems.isAdded(item, in: [extra]))
        #expect(!DayItems.isAdded(item, in: [sleep, Extra(kind: "heart", text: "HRV 42 ms")]))
        #expect(DayItems.toggled(item, in: [sleep, old, extra]) == [sleep])
        #expect(DayItems.toggled(item, in: [sleep]) == [sleep, extra])
    }

    /// The tile's reason is the one that drives the level (`StressModel.leadingFactor`): for Elevated or High the
    /// largest weight x z, for Low the most negative; Normal keeps the HRV reason.
    @Test func stressDetailIsTheLeadingReason() throws {
        func estimate(_ level: StressLevel, hrv: Double, resting: Double, sleep: Double) -> StressEstimate {
            .level(
                level,
                factors: [
                    StressFactor(kind: .hrv, value: 0, usual: 0, z: hrv, text: "HRV as usual"),
                    StressFactor(kind: .resting, value: 0, usual: 0, z: resting, text: "resting heart rate +6 bpm"),
                    StressFactor(
                        kind: .sleep, value: 0, usual: 0, z: sleep, text: "slept 9 h 30 min, 2 h more than usual"),
                ],
                baselineFrom: "2026-11-19", baselineTo: "2026-12-18")
        }
        func detail(_ estimate: StressEstimate) throws -> String {
            try #require(items(DayFacts(day: "2026-12-19", stress: estimate)).first).detail
        }
        #expect(try detail(estimate(.elevated, hrv: 0.34, resting: 2.02, sleep: 2.02)) == "resting heart rate +6 bpm")
        #expect(try detail(estimate(.high, hrv: 0.34, resting: 2.02, sleep: 2.02)) == "resting heart rate +6 bpm")
        #expect(
            try detail(estimate(.low, hrv: -0.4, resting: 0, sleep: -2.7)) == "slept 9 h 30 min, 2 h more than usual")
        #expect(try detail(estimate(.normal, hrv: 0.1, resting: 2, sleep: 0)) == "HRV as usual")
    }

    /// Without a level the tile says why, has no reason line and no extra: it cannot be added, it never counts as
    /// added, and a tap changes nothing. With no HRV at all in the days before (no Apple Watch, or no access), there is
    /// no stress tile.
    @Test func notEnoughDataItem() throws {
        let sleep = Extra(kind: "sleep", text: "7 h asleep")
        let old = Extra(kind: "stress", text: "Elevated · HRV \u{2212}21%")
        let steps = MovementFact(steps: 8_432, exerciseMinutes: nil, daylightMinutes: nil)
        #expect(items(DayFacts(day: "2026-12-19", stress: .notEnoughData(hrvDays: 0), movement: steps)).map(\.id)
            == ["steps"])
        let cases: [(StressEstimate, String)] = [
            (.notEnoughData(hrvDays: 13), "Stress: not enough Watch data yet"),
            (.notEnoughData(hrvDays: 1), "Stress: not enough Watch data yet"),
            (.noHRVForDay, "Stress: no HRV for this day"),
        ]
        for (estimate, title) in cases {
            let result = items(DayFacts(day: "2026-12-19", stress: estimate, movement: steps))
            #expect(result.map(\.id) == ["stress", "steps"])
            let item = result[0]
            #expect(item.kind == .stress)
            #expect(item.title == title)
            #expect(item.detail.isEmpty)
            #expect(item.extra == nil)
            #expect(item.bullet == nil)
            #expect(item.accessibilityText == title)
            #expect(!DayItems.isAdded(item, in: [sleep, old]))
            #expect(DayItems.toggled(item, in: [sleep]) == [sleep])
            #expect(DayItems.toggled(item, in: [sleep, old]) == [sleep, old])
        }
    }

    @Test func workoutAndEventItems() throws {
        let run = WorkoutFact(
            id: "w1", name: "Running", noun: "run", start: at("2026-12-19 07:00"), duration: 1_860, distance: 5_240)
        let yoga = WorkoutFact(
            id: "w2", name: "Yoga", noun: "session", start: at("2026-12-19 18:00"), duration: 2_700, distance: nil)
        let dentist = EventFact(
            id: "e1", title: "Dentist", start: at("2026-12-19 17:00"), end: at("2026-12-19 17:45"), isAllDay: false)
        let holiday = EventFact(
            id: "e2", title: "Holiday", start: at("2026-12-19 00:00"), end: at("2026-12-20 00:00"), isAllDay: true)
        let result = items(DayFacts(day: "2026-12-19", workouts: [yoga, run], events: [dentist, holiday]))
        #expect(result.map(\.id) == ["workout-w1", "workout-w2", "event-e2", "event-e1"])
        let r = result[0]
        #expect(r.title == "Running")
        #expect(r.detail == "07:00 · 5.2 km · 31 min")
        #expect(r.extra == Extra(kind: "workout", text: "Running · 5.2 km · 31 min"))
        #expect(r.bullet == "Running 5.2 km")
        #expect(r.accessibilityText == "Workout: Running · 5.2 km · 31 min")
        let y = result[1]
        #expect(y.bullet == "Yoga 45 min")
        #expect(y.detail == "18:00 · 45 min")
        #expect(y.extra?.text == "Yoga · 45 min")
        let h = result[2]
        #expect(h.detail == "All day")
        #expect(h.extra == Extra(kind: "event", text: "Holiday · All day"))
        #expect(h.accessibilityText == "Event: Holiday, all day")
        let d = result[3]
        #expect(d.title == "Dentist")
        #expect(d.detail == "17:00–17:45")
        #expect(d.extra?.text == "Dentist · 17:00–17:45")
        #expect(d.bullet == "Dentist")
        #expect(d.accessibilityText == "Event: Dentist, 17:00 to 17:45")

        let blank = EventFact(
            id: "e3", title: " \n ", start: at("2026-12-19 09:00"), end: at("2026-12-19 10:00"), isAllDay: false)
        #expect(items(DayFacts(day: "d", events: [blank]))[0].title == "Event")
    }

    @Test func itemsSkipMissingParts() {
        #expect(items(DayFacts(day: "2026-12-19")).isEmpty)
        #expect(items(DayFacts(day: "d", stress: nil)).isEmpty)
        let zero = MovementFact(steps: 0, exerciseMinutes: nil, daylightMinutes: nil)
        #expect(items(DayFacts(day: "d", movement: zero)).isEmpty)
        let events = (0..<10).map {
            EventFact(
                id: "\($0)", title: "E\($0)", start: at("2026-12-19 09:00").addingTimeInterval(Double($0) * 3_600),
                end: at("2026-12-19 10:00").addingTimeInterval(Double($0) * 3_600), isAllDay: false)
        }
        let result = items(DayFacts(day: "d", events: events))
        #expect(result.count == DayItems.maxEvents)
        #expect(result.map(\.id) == (0..<8).map { "event-\($0)" })
    }

    @Test func toggleRules() throws {
        let sleep = try #require(items(DayFacts(day: "d", sleep: sleepFact)).first)
        #expect(DayItems.isAdded(sleep, in: [Extra(kind: "sleep", text: "old")]))
        #expect(!DayItems.isAdded(sleep, in: []))
        #expect(DayItems.toggled(sleep, in: [Extra(kind: "sleep", text: "old")]).isEmpty)
        #expect(DayItems.toggled(sleep, in: []) == [try #require(sleep.extra)])

        let run = WorkoutFact(
            id: "w1", name: "Running", noun: "run", start: at("2026-12-19 07:00"), duration: 1_860, distance: 5_240)
        let workout = try #require(items(DayFacts(day: "d", workouts: [run])).first)
        let workoutExtra = try #require(workout.extra)
        let imported = Extra(kind: "workout", text: "Running · 5 km · 30 min")
        let input = [Extra(kind: "mood", text: "Calm"), imported]
        #expect(!DayItems.isAdded(workout, in: input))
        #expect(DayItems.isAdded(workout, in: [workoutExtra]))
        let added = DayItems.toggled(workout, in: input)
        #expect(added == input + [workoutExtra])
        #expect(DayItems.toggled(workout, in: added) == input)
        #expect(DayItems.toggled(workout, in: [workoutExtra, workoutExtra]).isEmpty)
    }

    /// The day's State of Mind from Health is one item a day, after stress. Any mood extra (the mood sheet's, an
    /// import's) counts as added, and a tap then removes every mood extra: it never replaces one silently.
    @Test func healthMoodItemToggles() throws {
        let mood = MoodCheckIn(valence: .pleasant, labels: [.calm, .happy], associations: [.work])
        let result = items(
            DayFacts(
                day: "2026-12-19", sleep: sleepFact, stress: elevated(), mood: mood,
                movement: MovementFact(steps: 8_432, exerciseMinutes: nil, daylightMinutes: nil)))
        #expect(result.map(\.id) == ["sleep", "stress", "mood", "steps"])
        let item = result[2]
        #expect(item.kind == .mood)
        #expect(item.title == "Calm, Happy")
        #expect(item.detail == "Mood from Health")
        #expect(item.extra == Extra(kind: "mood", text: "Calm, Happy · Work"))
        #expect(item.extra == mood.extra)
        #expect(item.bullet == nil)
        #expect(item.accessibilityText == "Mood: Calm, Happy · Work")

        // No label: the title is the valence title.
        let plain = try #require(
            items(DayFacts(day: "d", mood: MoodCheckIn(valence: .slightlyUnpleasant, associations: [.weather]))).first)
        #expect(plain.title == "Slightly Unpleasant")
        #expect(plain.extra?.text == "Slightly Unpleasant · Weather")
        #expect(plain.accessibilityText == "Mood: Slightly Unpleasant · Weather")

        let sheet = Extra(kind: "mood", text: "Stressed · Work")
        let imported = Extra(kind: "mood", text: "Gratidão")
        let sleep = Extra(kind: "sleep", text: "7 h asleep")
        #expect(DayItems.isAdded(item, in: [sheet]))
        #expect(DayItems.isAdded(item, in: [imported]))
        let extra = try #require(item.extra)
        #expect(DayItems.isAdded(item, in: [extra]))
        #expect(!DayItems.isAdded(item, in: [sleep]))
        #expect(!DayItems.isAdded(item, in: []))
        #expect(DayItems.toggled(item, in: [sleep, sheet, imported]) == [sleep])
        #expect(DayItems.toggled(item, in: [sleep]) == [sleep, extra])
        #expect(DayItems.toggled(item, in: DayItems.toggled(item, in: [sleep])) == [sleep])
    }
}
