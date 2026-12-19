import Foundation

/// Writing prompts the day's facts suggest. They never say more than the facts: the word "stress" appears in one
/// prompt only.
public enum DayPrompts {
    public static let maxPrompts = 3

    /// At most `maxPrompts`, in this order: sleep, HRV or resting heart rate, the day's last workout, many places, the
    /// first event that is not all-day (else the first all-day event). An event without a title gets no prompt. With
    /// none of them, one general prompt.
    public static func prompts(_ facts: DayFacts, placeCount: Int, isToday: Bool) -> [String] {
        var result: [String] = []
        if let sleep = facts.sleep, let trend = sleep.trend, let asleep = DayText.duration(sleep.night.asleep) {
            result.append(
                trend == .lower
                    ? "You slept \(asleep), less than usual. How did the day feel?"
                    : "You slept \(asleep), more than usual. Did you feel rested?")
        }
        if let heart = facts.heart {
            if heart.hrvTrend == .lower {
                result.append("Your HRV was lower than usual. That may mean stress. How did you feel?")
            } else if heart.restingTrend == .higher {
                result.append("Your resting heart rate was higher than usual. How was your energy?")
            }
        }
        if let workout = facts.workouts.max(by: { $0.start < $1.start }) {
            let the = isToday ? "today's" : "the"
            result.append(
                facts.weekWorkouts > 1
                    ? "\(facts.weekWorkouts) workouts this week. How was \(the) \(workout.noun)?"
                    : "How was \(the) \(workout.noun)?")
        }
        if placeCount >= 2 { result.append("You were at \(placeCount) places. What was the best moment?") }
        let titled = facts.events.compactMap { event -> (title: String, isAllDay: Bool)? in
            let title = DayText.oneLine(event.title)
            return title.isEmpty ? nil : (title, event.isAllDay)
        }
        if let event = titled.first(where: { !$0.isAllDay }) ?? titled.first {
            result.append("How did \(event.title) go?")
        }
        if result.isEmpty { return ["What was the best moment of the day?"] }
        return Array(result.prefix(maxPrompts))
    }
}
