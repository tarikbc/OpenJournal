import Foundation

/// Writing prompts the day's facts suggest. They never say more than the facts: the stress prompts say "looks" or
/// "looked", because the level is an estimate.
public enum DayPrompts {
    public static let maxPrompts = 3

    /// At most `maxPrompts`, in this order: sleep, the stress level (elevated or high, or low; none for normal), the
    /// day's last workout, many places, the first event that is not all-day (else the first all-day event). An event
    /// without a title gets no prompt. With none of them, one general prompt.
    public static func prompts(_ facts: DayFacts, placeCount: Int, isToday: Bool) -> [String] {
        var result: [String] = []
        if let sleep = facts.sleep, let trend = sleep.trend, let asleep = DayText.duration(sleep.night.asleep) {
            result.append(
                trend == .lower
                    ? "You slept \(asleep), less than usual. How did the day feel?"
                    : "You slept \(asleep), more than usual. Did you feel rested?")
        }
        if case .level(let level, _, _, _)? = facts.stress {
            switch level {
            case .elevated, .high:
                result.append(
                    isToday
                        ? "Your stress looks elevated today. What weighed on you?"
                        : "Your stress looked elevated that day. What weighed on you?")
            case .low:
                result.append(
                    isToday ? "Your stress looks low today. What helped?" : "Your stress looked low that day. What helped?")
            case .normal:
                break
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
