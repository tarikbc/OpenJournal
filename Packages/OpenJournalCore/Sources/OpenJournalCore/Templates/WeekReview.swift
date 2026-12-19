import Foundation

/// What the week in review says about the 7 journal days Monday … Sunday that end on `end`.
public struct WeekReviewFacts: Sendable, Equatable {
    public var start: String
    public var end: String
    public var daysWritten: Int
    /// Mood words, most used first (ties: first seen).
    public var moods: [String]
    public var workouts: Int
    /// Place names, most used first (ties: first seen).
    public var places: [String]

    public init(start: String, end: String, daysWritten: Int, moods: [String], workouts: Int, places: [String]) {
        self.start = start
        self.end = end
        self.daysWritten = daysWritten
        self.moods = moods
        self.workouts = workouts
        self.places = places
    }
}

public enum WeekReview {
    private static let moodLimit = 3
    private static let placeLimit = 5

    /// True for a Sunday. False for a day that is not a date.
    public static func isReviewDay(_ day: String) -> Bool {
        CalendarDay(day)?.weekday == 1
    }

    /// The facts of the 7 journal days ending on `day`. An entry's journal day decides, never its creation time.
    /// Conflict copies count for days written only.
    public static func facts(entries: [Entry], endingOn day: String) -> WeekReviewFacts {
        guard let last = CalendarDay(day) else {
            return WeekReviewFacts(start: day, end: day, daysWritten: 0, moods: [], workouts: 0, places: [])
        }
        let first = last.adding(days: -6)
        let inWeek = entries.enumerated().compactMap { offset, entry -> (Int, Entry, CalendarDay)? in
            guard let entryDay = CalendarDay(entry.day), entryDay >= first, entryDay <= last else { return nil }
            return (offset, entry, entryDay)
        }
        .sorted { ($0.2, $0.0) < ($1.2, $1.0) }

        var folder = Folder()
        var moods = Ranking()
        var places = Ranking()
        var workouts = 0
        for (_, entry, _) in inWeek where entry.conflictOf == nil {
            var seenMoods: Set<[UInt8]> = []
            for word in ContentStats.moodWords(entry.extras) {
                let key = folder.fold(word)
                if seenMoods.insert(key).inserted { moods.add(key, word) }
            }
            var seenPlaces: Set<[UInt8]> = []
            for place in entry.places {
                let name = place.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let key = folder.fold(name)
                if !name.isEmpty, seenPlaces.insert(key).inserted { places.add(key, name) }
            }
            workouts += entry.extras.filter { $0.kind == "workout" }.count
        }
        return WeekReviewFacts(
            start: first.text, end: last.text, daysWritten: Set(inWeek.map(\.2)).count, moods: moods.ranked,
            workouts: workouts, places: places.ranked)
    }

    /// The lines as bullets, then the "Best moment" and "Next week" headings with an empty bullet each.
    public static func body(_ facts: WeekReviewFacts, sleepAverage: TimeInterval?, healthWorkouts: Int?) -> String {
        let lines =
            ["Days written: \(facts.daysWritten) of 7"]
            + factLines(facts, sleepAverage: sleepAverage, healthWorkouts: healthWorkouts)
        return lines.map { "- " + $0 }.joined(separator: "\n") + "\n\n**Best moment**\n- \n\n**Next week**\n- "
    }

    /// The lines after "Days written", in order: "Moods", "Sleep", "Workouts" (the bigger of the entries' and Health's
    /// count), "Places". A line with nothing is left out. The calendar's card shows the same lines.
    public static func factLines(_ facts: WeekReviewFacts, sleepAverage: TimeInterval?, healthWorkouts: Int?)
        -> [String]
    {
        var lines: [String] = []
        let moods = facts.moods.prefix(moodLimit)
        if !moods.isEmpty { lines.append("Moods: " + moods.joined(separator: ", ")) }
        if let sleepAverage, let duration = DayText.duration(sleepAverage) {
            lines.append("Sleep: \(duration) a night on average")
        }
        let workouts = max(facts.workouts, healthWorkouts ?? 0)
        if workouts > 0 { lines.append("Workouts: \(workouts)") }
        let places = facts.places.prefix(placeLimit)
        if !places.isEmpty { lines.append("Places: " + places.joined(separator: ", ")) }
        return lines
    }

    /// "Week in review, 14–20 Dec" in the locale's own range form.
    public static func title(_ facts: WeekReviewFacts, locale: Locale) -> String {
        guard let start = CalendarDay(facts.start), let end = CalendarDay(facts.end) else {
            return "Week in review"
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        func date(_ day: CalendarDay) -> Date {
            calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12)) ?? Date()
        }
        var style = Date.IntervalFormatStyle(date: .omitted, time: .omitted, locale: locale, calendar: calendar)
        style.timeZone = calendar.timeZone
        let range = style.day().month(.abbreviated).format(date(start)..<date(end))
        return "Week in review, " + range
    }

    /// Counts of folded names, with the first spelling and the first-seen order.
    private struct Ranking {
        private var counts: [[UInt8]: Int] = [:]
        private var order: [[UInt8]] = []
        private var spellings: [[UInt8]: String] = [:]

        mutating func add(_ key: [UInt8], _ spelling: String) {
            if counts[key] == nil {
                order.append(key)
                spellings[key] = spelling
            }
            counts[key, default: 0] += 1
        }

        var ranked: [String] {
            order.enumerated()
                .sorted { a, b in
                    let (ca, cb) = (counts[a.element] ?? 0, counts[b.element] ?? 0)
                    return ca != cb ? ca > cb : a.offset < b.offset
                }
                .compactMap { spellings[$0.element] }
        }
    }
}
