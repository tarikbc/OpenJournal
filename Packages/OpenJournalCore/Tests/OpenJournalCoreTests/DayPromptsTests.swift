import Foundation
import Testing

@testable import OpenJournalCore

@Suite struct DayPromptsTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func sleep(_ seconds: TimeInterval, _ trend: Trend?) -> SleepFact {
        SleepFact(night: SleepNight(asleep: seconds, bedtime: start, wake: start.addingTimeInterval(seconds)), trend: trend)
    }

    private func workout(noun: String = "run") -> WorkoutFact {
        WorkoutFact(id: "w", name: "Running", noun: noun, start: start, duration: 1_800, distance: nil)
    }

    private func event(_ title: String, allDay: Bool) -> EventFact {
        EventFact(id: title, title: title, start: start, end: start.addingTimeInterval(3_600), isAllDay: allDay)
    }

    /// An estimate with `level` (one HRV reason).
    private func stress(_ level: StressLevel) -> StressEstimate {
        .level(
            level, factors: [StressFactor(kind: .hrv, value: 41, usual: 52, z: 1.8, text: "HRV 21% below your normal")],
            baselineFrom: "2026-11-19", baselineTo: "2026-12-18")
    }

    @Test func promptOrderAndLimit() {
        let facts = DayFacts(
            day: "d", sleep: sleep(18_600, .lower), stress: stress(.elevated), workouts: [workout()],
            events: [event("Dentist", allDay: false)])
        #expect(
            DayPrompts.prompts(facts, placeCount: 4, isToday: true) == [
                "You slept 5 h 10 min, less than usual. How did the day feel?",
                "Your stress looks elevated today. What weighed on you?",
                "How was today's run?",
            ])
    }

    /// The stress level's prompt takes the place of the HRV and resting heart rate prompts: elevated or high asks
    /// what weighed on you, low what helped; normal, or no level, has none. A past day says "looked ... that day".
    @Test func stressPrompts() {
        func prompts(_ estimate: StressEstimate?, today: Bool) -> [String] {
            DayPrompts.prompts(DayFacts(day: "d", stress: estimate), placeCount: 0, isToday: today)
        }
        let weighed = "Your stress looks elevated today. What weighed on you?"
        let weighedThen = "Your stress looked elevated that day. What weighed on you?"
        #expect(prompts(stress(.elevated), today: true) == [weighed])
        #expect(prompts(stress(.high), today: true) == [weighed])
        #expect(prompts(stress(.elevated), today: false) == [weighedThen])
        #expect(prompts(stress(.high), today: false) == [weighedThen])
        #expect(prompts(stress(.low), today: true) == ["Your stress looks low today. What helped?"])
        #expect(prompts(stress(.low), today: false) == ["Your stress looked low that day. What helped?"])

        let general = ["What was the best moment of the day?"]
        #expect(prompts(stress(.normal), today: true) == general)
        #expect(prompts(stress(.normal), today: false) == general)
        #expect(prompts(.notEnoughData(hrvDays: 13), today: true) == general)
        #expect(prompts(.noHRVForDay, today: false) == general)
        #expect(prompts(nil, today: true) == general)

        // After the sleep prompt, before the workout's.
        let facts = DayFacts(
            day: "d", sleep: sleep(32_400, .higher), stress: stress(.low), workouts: [workout()])
        #expect(
            DayPrompts.prompts(facts, placeCount: 0, isToday: false) == [
                "You slept 9 h, more than usual. Did you feel rested?",
                "Your stress looked low that day. What helped?",
                "How was the run?",
            ])
    }

    @Test func promptTexts() {
        func only(_ facts: DayFacts, places: Int = 0, today: Bool = true) -> [String] {
            DayPrompts.prompts(facts, placeCount: places, isToday: today)
        }
        #expect(
            only(DayFacts(day: "d", sleep: sleep(18_600, .lower)))
                == ["You slept 5 h 10 min, less than usual. How did the day feel?"])
        #expect(
            only(DayFacts(day: "d", sleep: sleep(32_400, .higher)))
                == ["You slept 9 h, more than usual. Did you feel rested?"])
        #expect(only(DayFacts(day: "d", sleep: sleep(32_400, nil))) == ["What was the best moment of the day?"])
        #expect(
            only(DayFacts(day: "d", workouts: [workout()], weekWorkouts: 3))
                == ["3 workouts this week. How was today's run?"])
        #expect(
            only(DayFacts(day: "d", workouts: [workout()], weekWorkouts: 3), today: false)
                == ["3 workouts this week. How was the run?"])
        #expect(only(DayFacts(day: "d", workouts: [workout()], weekWorkouts: 1)) == ["How was today's run?"])
        #expect(
            only(DayFacts(day: "d"), places: 4) == ["You were at 4 places. What was the best moment?"])
        #expect(only(DayFacts(day: "d"), places: 1) == ["What was the best moment of the day?"])
        #expect(
            only(DayFacts(day: "d", events: [event("Holiday", allDay: true), event("Dentist", allDay: false)]))
                == ["How did Dentist go?"])
        #expect(only(DayFacts(day: "d", events: [event("Holiday", allDay: true)])) == ["How did Holiday go?"])
    }

    /// An event without a title (empty or only spaces) gets no prompt: never "How did  go?".
    @Test func blankEventTitleIsSkipped() {
        func only(_ events: [EventFact]) -> [String] {
            DayPrompts.prompts(DayFacts(day: "d", events: events), placeCount: 0, isToday: true)
        }
        #expect(only([event(" \n\t", allDay: false), event("Dentist", allDay: false)]) == ["How did Dentist go?"])
        #expect(only([event("", allDay: false), event("Holiday", allDay: true)]) == ["How did Holiday go?"])
        #expect(only([event("  ", allDay: false), event("", allDay: true)]) == ["What was the best moment of the day?"])
    }

    @Test func lastWorkoutNames() {
        let early = WorkoutFact(id: "a", name: "Yoga", noun: "session", start: start, duration: 60, distance: nil)
        let late = WorkoutFact(
            id: "b", name: "Running", noun: "run", start: start.addingTimeInterval(7_200), duration: 60, distance: nil)
        #expect(
            DayPrompts.prompts(DayFacts(day: "d", workouts: [late, early]), placeCount: 0, isToday: false)
                == ["How was the run?"])
    }

    @Test func fallbackPrompt() {
        #expect(
            DayPrompts.prompts(DayFacts(day: "d"), placeCount: 0, isToday: true)
                == ["What was the best moment of the day?"])
    }
}
