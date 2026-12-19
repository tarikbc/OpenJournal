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

    @Test func promptOrderAndLimit() {
        let facts = DayFacts(
            day: "d", sleep: sleep(18_600, .lower),
            heart: HeartFact(hrv: 30, hrvTrend: .lower, resting: nil, restingTrend: nil),
            workouts: [workout()], events: [event("Dentist", allDay: false)])
        #expect(
            DayPrompts.prompts(facts, placeCount: 4, isToday: true) == [
                "You slept 5 h 10 min, less than usual. How did the day feel?",
                "Your HRV was lower than usual. That may mean stress. How did you feel?",
                "How was today's run?",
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
        let resting = HeartFact(hrv: nil, hrvTrend: nil, resting: 70, restingTrend: .higher)
        #expect(
            only(DayFacts(day: "d", heart: resting))
                == ["Your resting heart rate was higher than usual. How was your energy?"])
        let hrvHigher = HeartFact(hrv: 70, hrvTrend: .higher, resting: nil, restingTrend: nil)
        #expect(only(DayFacts(day: "d", heart: hrvHigher)) == ["What was the best moment of the day?"])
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
