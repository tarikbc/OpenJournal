import Testing
@testable import OpenJournal

/// The "Your day" card's prompt row, and the reading view's rows for the extras the card adds.
@MainActor
struct YourDayCardTests {
    /// The extras of the card show an icon and a title of their own; the kinds of the Apple Journal import keep theirs.
    @Test func extraRowKinds() {
        #expect(ExtraRow.systemImage("sleep") == "bed.double")
        #expect(ExtraRow.title("sleep") == "Sleep")
        #expect(ExtraRow.systemImage("stress") == "waveform.path.ecg")
        #expect(ExtraRow.title("stress") == "Stress")
        // The heart extras of older entries still show as they were.
        #expect(ExtraRow.systemImage("heart") == "heart")
        #expect(ExtraRow.title("heart") == "Heart")
        #expect(ExtraRow.systemImage("steps") == "figure.walk")
        #expect(ExtraRow.title("steps") == "Movement")
        #expect(ExtraRow.systemImage("event") == "calendar")
        #expect(ExtraRow.title("event") == "Event")
        #expect(ExtraRow.systemImage("workout") == "figure.run")
        #expect(ExtraRow.title("workout") == "Workout")
        #expect(ExtraRow.systemImage("activity") == "figure.walk")
        #expect(ExtraRow.title("activity") == "Activity")
    }

    /// A prompt that is a whole line of the text (also as a bullet or in bold) leaves the row; one inside a longer
    /// line stays. The others keep their position, so their identifiers do not move.
    @Test func promptsInTheTextAreHidden() {
        let prompts = [
            "You slept 6 h 5 min, less than usual. How did the day feel?",
            "You were at 2 places. What was the best moment?",
            "3 workouts this week. How was today's run?",
        ]
        #expect(YourDayCard.shownPrompts(prompts, text: "").map(\.offset) == [0, 1, 2])
        #expect(YourDayCard.shownPrompts(prompts, text: "* ").map(\.offset) == [0, 1, 2])

        let text = "* Gym at 7\nYou slept 6 h 5 min, less than usual. How did the day feel?\nGood\n"
        #expect(YourDayCard.shownPrompts(prompts, text: text).map(\.offset) == [1, 2])

        let styled =
            "* **You were at 2 places. What was the best moment?**\n  3 workouts this week. How was today's run?  "
        #expect(YourDayCard.shownPrompts(prompts, text: styled).map(\.offset) == [0])

        let inside = "I read \"3 workouts this week. How was today's run?\" and smiled"
        #expect(YourDayCard.shownPrompts(prompts, text: inside).map(\.element) == prompts)
    }
}
