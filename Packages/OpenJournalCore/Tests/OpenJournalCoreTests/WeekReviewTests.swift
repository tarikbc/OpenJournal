import Foundation
import Testing

@testable import OpenJournalCore

struct WeekReviewTests {
    @Test func isReviewDay() {
        #expect(WeekReview.isReviewDay("2026-12-20"))
        #expect(!WeekReview.isReviewDay("2026-12-21"))
        #expect(!WeekReview.isReviewDay("2026-12-19"))
        #expect(!WeekReview.isReviewDay("nonsense"))
    }

    @Test func reviewWeekUsesJournalDays() {
        let sunday = entry("2026-12-20", created: "2026-12-21 00:40")
        let monday = entry("2026-12-14", created: "2026-12-14 08:00")
        let before = entry("2026-12-13", created: "2026-12-13 08:00")
        let after = entry("2026-12-21", created: "2026-12-21 08:00")
        let facts = WeekReview.facts(entries: [sunday, monday, before, after], endingOn: "2026-12-20")
        #expect(facts.start == "2026-12-14" && facts.end == "2026-12-20")
        #expect(facts.daysWritten == 2)
    }

    @Test func conflictCopiesCountForDaysOnly() {
        let a = entry("2026-12-15", extras: [mood("Calm"), Extra(kind: "workout", text: "Run")])
        let copy = entry(
            "2026-12-16", places: [place("Park", at: P)], extras: [mood("Sad"), Extra(kind: "workout", text: "Run")],
            conflictOf: a.id)
        let facts = WeekReview.facts(entries: [a, copy], endingOn: "2026-12-20")
        #expect(facts.daysWritten == 2)
        #expect(facts.moods == ["Calm"] && facts.workouts == 1 && facts.places.isEmpty)
    }

    @Test func ranking() {
        let entries = [
            entry("2026-12-14", places: [place("Café", at: P)], extras: [mood("Calm, Happy · x")]),
            entry("2026-12-15", places: [place("Gym", at: P), place("cafe", at: P)], extras: [mood("Happy")]),
            entry("2026-12-16", places: [place("Gym", at: P)], extras: [mood("Tired")]),
        ]
        let facts = WeekReview.facts(entries: entries, endingOn: "2026-12-20")
        #expect(facts.moods == ["Happy", "Calm", "Tired"])
        #expect(facts.places == ["Café", "Gym"])
    }

    private let full = WeekReviewFacts(
        start: "2026-12-14", end: "2026-12-20", daysWritten: 5, moods: ["Calm", "Happy", "Tired", "Sad"], workouts: 2,
        places: ["A", "B", "C", "D", "E", "F"])

    @Test func reviewBody() {
        #expect(
            WeekReview.body(full, sleepAverage: 7.5 * 3600, healthWorkouts: 3)
                == """
                - Days written: 5 of 7
                - Moods: Calm, Happy, Tired
                - Sleep: 7 h 30 min a night on average
                - Workouts: 3
                - Places: A, B, C, D, E

                **Best moment**
                - 

                **Next week**
                - 
                """)
    }

    @Test func reviewBodyLeavesOutEmptyLines() {
        var facts = full
        facts.moods = []
        facts.workouts = 0
        facts.places = []
        let body = WeekReview.body(facts, sleepAverage: nil, healthWorkouts: nil)
        #expect(body == "- Days written: 5 of 7\n\n**Best moment**\n- \n\n**Next week**\n- ")
        let workouts = WeekReview.body(full, sleepAverage: nil, healthWorkouts: 1)
        #expect(workouts.contains("- Workouts: 2\n"))
        #expect(!workouts.contains("Sleep"))
    }

    /// The calendar card's lines: the body's lines after "Days written", each only when it has something.
    @Test func factLines() {
        #expect(
            WeekReview.factLines(full, sleepAverage: 7.5 * 3600, healthWorkouts: 3) == [
                "Moods: Calm, Happy, Tired", "Sleep: 7 h 30 min a night on average", "Workouts: 3",
                "Places: A, B, C, D, E",
            ])
        var facts = full
        facts.moods = []
        facts.workouts = 0
        facts.places = []
        #expect(WeekReview.factLines(facts, sleepAverage: nil, healthWorkouts: nil).isEmpty)
        #expect(WeekReview.factLines(facts, sleepAverage: nil, healthWorkouts: 0).isEmpty)
        #expect(WeekReview.factLines(facts, sleepAverage: nil, healthWorkouts: 4) == ["Workouts: 4"])
    }

    @Test func title() {
        let title = WeekReview.title(full, locale: Locale(identifier: "en_GB"))
        #expect(title.hasPrefix("Week in review, "))
        #expect(title.contains("14") && title.contains("20") && title.contains("Dec"))
    }
}
