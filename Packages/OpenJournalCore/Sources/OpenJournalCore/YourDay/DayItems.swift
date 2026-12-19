import Foundation

public enum DayItemKind: String, Sendable, Equatable {
    case sleep, heart, mood, steps, workout, event
}

/// One tile of the card. Tapping it adds `extra` to the entry (or removes it again).
public struct DayItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: DayItemKind
    public let title: String
    public let detail: String
    public let extra: Extra
    /// The text of the "add as a bullet" button, for a workout or an event.
    public let bullet: String?
    public let accessibilityText: String

    public init(
        id: String, kind: DayItemKind, title: String, detail: String, extra: Extra, bullet: String?,
        accessibilityText: String
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.extra = extra
        self.bullet = bullet
        self.accessibilityText = accessibilityText
    }
}

public enum DayItems {
    public static let maxEvents = 8

    /// The tiles for `facts`, in this order: sleep, heart, mood, steps, workouts by start, events (all-day first, then
    /// by start, at most `maxEvents`). A part with no data has no tile.
    public static func items(_ facts: DayFacts, locale: Locale, timeZone: TimeZone) -> [DayItem] {
        var result: [DayItem] = []
        if let sleep = facts.sleep, let item = sleepItem(sleep, locale: locale, timeZone: timeZone) { result.append(item) }
        if let heart = facts.heart, let item = heartItem(heart) { result.append(item) }
        if let mood = facts.mood { result.append(moodItem(mood)) }
        if let movement = facts.movement, let item = stepsItem(movement, locale: locale) { result.append(item) }
        for workout in facts.workouts.sorted(by: { $0.start < $1.start }) {
            result.append(workoutItem(workout, locale: locale, timeZone: timeZone))
        }
        let events = facts.events.enumerated().sorted { a, b in
            if a.element.isAllDay != b.element.isAllDay { return a.element.isAllDay }
            if a.element.start != b.element.start { return a.element.start < b.element.start }
            return a.offset < b.offset
        }
        for (_, event) in events.prefix(maxEvents) {
            result.append(eventItem(event, locale: locale, timeZone: timeZone))
        }
        return result
    }

    /// Sleep, heart, mood and steps are one item a day: any extra of that kind counts (any mood, also the mood sheet's
    /// or an import's). A workout or an event counts when an extra has the same kind and text.
    public static func isAdded(_ item: DayItem, in extras: [Extra]) -> Bool {
        extras.contains { matches(item, $0) }
    }

    /// Removes every extra that counts as `item`, or, when there is none, appends `item.extra`.
    public static func toggled(_ item: DayItem, in extras: [Extra]) -> [Extra] {
        isAdded(item, in: extras) ? extras.filter { !matches(item, $0) } : extras + [item.extra]
    }

    private static func matches(_ item: DayItem, _ extra: Extra) -> Bool {
        switch item.kind {
        case .sleep, .heart, .mood, .steps: extra.kind == item.extra.kind
        case .workout, .event: extra == item.extra
        }
    }

    // MARK: Items

    /// The tile's detail is the bedtime and the wake time, then the trend word ("23:55–06:20 · less than usual").
    private static func sleepItem(_ fact: SleepFact, locale: Locale, timeZone: TimeZone) -> DayItem? {
        guard let asleep = DayText.duration(fact.night.asleep) else { return nil }
        let bedtime = DayText.time(fact.night.bedtime, locale: locale, timeZone: timeZone)
        let wake = DayText.time(fact.night.wake, locale: locale, timeZone: timeZone)
        let word = fact.trend.map { $0 == .lower ? "less than usual" : "more than usual" }
        let lead = "\(asleep) asleep" + (word.map { ", \($0)" } ?? "")
        let times = "\(bedtime)–\(wake)"
        var parts = [lead, times]
        for (label, total) in [("Deep", fact.night.deep), ("REM", fact.night.rem), ("Core", fact.night.core)] {
            if let total, total >= 60, let text = DayText.duration(total) { parts.append("\(label) \(text)") }
        }
        return DayItem(
            id: "sleep", kind: .sleep, title: asleep, detail: times + (word.map { " · \($0)" } ?? ""),
            extra: Extra(kind: "sleep", text: parts.joined(separator: " · ")), bullet: nil,
            accessibilityText: "Sleep: \(lead), \(bedtime) to \(wake)")
    }

    private static func heartItem(_ fact: HeartFact) -> DayItem? {
        func word(_ trend: Trend?, lower: String, higher: String) -> String? {
            trend.map { $0 == .lower ? lower : higher }
        }
        var parts: [String] = []
        let hrv = fact.hrv.flatMap { $0.isFinite ? Int($0.rounded()) : nil }
        let resting = fact.resting.flatMap { $0.isFinite ? Int($0.rounded()) : nil }
        if let hrv {
            parts.append("HRV \(hrv) ms" + (word(fact.hrvTrend, lower: ", lower than usual", higher: ", higher than usual") ?? ""))
        }
        if let resting {
            parts.append(
                "Resting heart rate \(resting) bpm"
                    + (word(fact.restingTrend, lower: ", lower than usual", higher: ", higher than usual") ?? ""))
        }
        guard !parts.isEmpty else { return nil }
        let title = hrv.map { "HRV \($0) ms" } ?? "\(resting ?? 0) bpm resting"
        let detail: String
        if hrv != nil, let text = word(fact.hrvTrend, lower: "HRV lower than usual", higher: "HRV higher than usual") {
            detail = text
        } else if resting != nil,
            let text = word(
                fact.restingTrend, lower: "Resting heart rate lower than usual",
                higher: "Resting heart rate higher than usual")
        {
            detail = text
        } else {
            detail = "Heart"
        }
        let text = parts.joined(separator: " · ")
        return DayItem(
            id: "heart", kind: .heart, title: title, detail: detail, extra: Extra(kind: "heart", text: text),
            bullet: nil, accessibilityText: "Heart: \(text)")
    }

    /// The day's State of Mind from Health: the title is the label part of the mood text (the labels, or the valence
    /// title), the extra is the mood text a check-in writes.
    private static func moodItem(_ mood: MoodCheckIn) -> DayItem {
        let extra = mood.extra
        return DayItem(
            id: "mood", kind: .mood, title: mood.labelText, detail: "Mood from Health", extra: extra, bullet: nil,
            accessibilityText: "Mood: \(extra.text)")
    }

    private static func stepsItem(_ fact: MovementFact, locale: Locale) -> DayItem? {
        var parts: [String] = []
        if let steps = fact.steps, steps > 0 { parts.append("\(DayText.count(steps, locale: locale)) steps") }
        if let minutes = fact.exerciseMinutes, minutes > 0 { parts.append("\(minutes) min exercise") }
        if let minutes = fact.daylightMinutes, minutes > 0, let text = DayText.duration(Double(minutes) * 60) {
            parts.append("\(text) in daylight")
        }
        guard let title = parts.first else { return nil }
        let text = parts.joined(separator: " · ")
        let rest = parts.dropFirst().joined(separator: " · ")
        return DayItem(
            id: "steps", kind: .steps, title: title, detail: rest.isEmpty ? "Movement" : rest,
            extra: Extra(kind: "steps", text: text), bullet: nil, accessibilityText: "Movement: \(text)")
    }

    /// The tile's detail is the start, the distance and the duration ("07:10 · 5.2 km · 31 min"); the extra and the
    /// bullet leave out the start.
    private static func workoutItem(_ workout: WorkoutFact, locale: Locale, timeZone: TimeZone) -> DayItem {
        let start = DayText.time(workout.start, locale: locale, timeZone: timeZone)
        let distance = workout.distance.flatMap { DayText.distance($0, locale: locale) }
        let duration = DayText.duration(workout.duration)
        let text = ([workout.name, distance, duration] as [String?]).compactMap { $0 }.joined(separator: " · ")
        return DayItem(
            id: "workout-\(workout.id)", kind: .workout, title: workout.name,
            detail: ([start, distance, duration] as [String?]).compactMap { $0 }.joined(separator: " · "),
            extra: Extra(kind: "workout", text: text),
            bullet: ([workout.name, distance ?? duration] as [String?]).compactMap { $0 }.joined(separator: " "),
            accessibilityText: "Workout: \(text)")
    }

    private static func eventItem(_ event: EventFact, locale: Locale, timeZone: TimeZone) -> DayItem {
        let cleaned = DayText.oneLine(event.title)
        let title = cleaned.isEmpty ? "Event" : cleaned
        if event.isAllDay {
            return DayItem(
                id: "event-\(event.id)", kind: .event, title: title, detail: "All day",
                extra: Extra(kind: "event", text: "\(title) · All day"), bullet: title,
                accessibilityText: "Event: \(title), all day")
        }
        let start = DayText.time(event.start, locale: locale, timeZone: timeZone)
        let end = DayText.time(event.end, locale: locale, timeZone: timeZone)
        return DayItem(
            id: "event-\(event.id)", kind: .event, title: title, detail: "\(start)–\(end)",
            extra: Extra(kind: "event", text: "\(title) · \(start)–\(end)"), bullet: title,
            accessibilityText: "Event: \(title), \(start) to \(end)")
    }
}
