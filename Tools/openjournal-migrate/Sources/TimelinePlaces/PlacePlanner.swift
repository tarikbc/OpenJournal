import Foundation
import OpenJournalCore

/// A name and address from a place of the journal (rule 1).
public struct PlaceName: Equatable, Hashable, Sendable {
    public var name: String
    public var address: String?

    public init(name: String, address: String? = nil) {
        self.name = name
        self.address = address
    }
}

/// One place to add to an entry: the visits of the day within 150 m of each other.
public struct PlannedPlace: Equatable, Sendable {
    /// The position of the first visit of the group.
    public var position: GeoPosition
    public var kind: PlaceKind
    /// The start of the first visit of the group (not clipped to the day window).
    public var firstStart: Date
    /// Time inside the day window, all merged visits. Overlapping visits count once.
    public var seconds: TimeInterval
    /// Rule (1): the nearest named place of the journal within 150 m.
    public var journalName: PlaceName?

    public init(
        position: GeoPosition, kind: PlaceKind, firstStart: Date, seconds: TimeInterval,
        journalName: PlaceName? = nil
    ) {
        self.position = position
        self.kind = kind
        self.firstStart = firstStart
        self.seconds = seconds
        self.journalName = journalName
    }
}

/// The places to add to one entry without places.
public struct EntryPlan: Equatable, Sendable {
    public var entryId: UUID
    public var day: String
    public var timeZone: String
    /// 1...5 places, by `firstStart`.
    public var places: [PlannedPlace]

    public init(entryId: UUID, day: String, timeZone: String, places: [PlannedPlace]) {
        self.entryId = entryId
        self.day = day
        self.timeZone = timeZone
        self.places = places
    }
}

/// `entries == withPlaces + toChange + noVisits + badDayOrZone`; `places == journalNames + toName`.
public struct PlanCounts: Equatable, Sendable {
    /// Entries that open.
    public var entries: Int
    public var unreadable: Int
    public var withPlaces: Int
    public var toChange: Int
    public var noVisits: Int
    public var badDayOrZone: Int
    public var places: Int
    public var journalNames: Int
    public var toName: Int

    public init(
        entries: Int, unreadable: Int, withPlaces: Int, toChange: Int, noVisits: Int,
        badDayOrZone: Int, places: Int, journalNames: Int, toName: Int
    ) {
        self.entries = entries
        self.unreadable = unreadable
        self.withPlaces = withPlaces
        self.toChange = toChange
        self.noVisits = noVisits
        self.badDayOrZone = badDayOrZone
        self.places = places
        self.journalNames = journalNames
        self.toName = toName
    }

    public var lines: [String] {
        [
            "Journal: \(entries) entries; \(withPlaces) have places and stay as they are; \(unreadable) more do not open and stay as they are.",
            "Entries to change: \(toChange) (places to add: \(places)). No visit on their day: \(noVisits). Day or time zone not readable: \(badDayOrZone).",
        ]
    }
}

public struct PlacesPlan: Equatable, Sendable {
    public var entries: [EntryPlan]
    public var counts: PlanCounts

    public init(entries: [EntryPlan], counts: PlanCounts) {
        self.entries = entries
        self.counts = counts
    }
}

/// Decides which places of its journal day each entry without places gets (design §5.3).
public enum PlacePlanner {
    public static let mergeMeters = 150.0
    public static let maxPlaces = 5
    public static let dayStartHour = 5
    public static let fallbackNames: Set<String> = ["Place", "Visited place"]

    /// 05:00 of `day` to 05:00 of the next calendar day, in the IANA zone `timeZone` (gregorian
    /// calendar, so a daylight-saving day has 23 or 25 hours). Nil for a day that is not a valid
    /// `yyyy-MM-dd` or an unknown zone.
    public static func dayWindow(day: String, timeZone: String) -> DateInterval? {
        guard (try? DayWindow(day: day)) != nil, let zone = TimeZone(identifier: timeZone) else {
            return nil
        }
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let noon = DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)
        guard let today = calendar.date(from: noon),
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: today),
            let start = calendar.date(bySettingHour: dayStartHour, minute: 0, second: 0, of: today),
            let end = calendar.date(bySettingHour: dayStartHour, minute: 0, second: 0, of: tomorrow),
            end > start
        else { return nil }
        return DateInterval(start: start, end: end)
    }

    /// `entries` are the entries that open; `unreadable` counts the others.
    public static func plan(entries: [Entry], unreadable: Int, visits: [TimelineVisit]) -> PlacesPlan {
        let index = VisitIndex(visits)
        let names = JournalNames(entries)
        var counts = PlanCounts(
            entries: entries.count, unreadable: unreadable, withPlaces: 0, toChange: 0, noVisits: 0,
            badDayOrZone: 0, places: 0, journalNames: 0, toName: 0)
        var plans: [EntryPlan] = []

        for entry in entries {
            guard entry.places.isEmpty else {
                counts.withPlaces += 1
                continue
            }
            guard let window = dayWindow(day: entry.day, timeZone: entry.timeZone) else {
                counts.badDayOrZone += 1
                continue
            }
            let dayVisits = index.visits(overlapping: window)
            guard !dayVisits.isEmpty else {
                counts.noVisits += 1
                continue
            }
            var places = keep(merge(dayVisits, window: window))
            for i in places.indices {
                places[i].journalName = names.nearest(to: places[i].position)
                if places[i].journalName == nil { counts.toName += 1 } else { counts.journalNames += 1 }
            }
            counts.toChange += 1
            counts.places += places.count
            plans.append(
                EntryPlan(entryId: entry.id, day: entry.day, timeZone: entry.timeZone, places: places))
        }
        return PlacesPlan(entries: plans, counts: counts)
    }

    // MARK: Merge and top 5 (Decision 6)

    private struct Group {
        let position: GeoPosition
        let firstStart: Date
        var kind: PlaceKind
        /// Each visit clipped to the day window.
        var intervals: [DateInterval]
    }

    /// `visits` in start order. A visit within 150 m of a group's position joins the nearest such
    /// group, else it starts a group. Kind: the first Home or Work of the group.
    private static func merge(_ visits: [TimelineVisit], window: DateInterval) -> [PlannedPlace] {
        var groups: [Group] = []
        for visit in visits {
            let clipped = DateInterval(
                start: max(visit.start, window.start), end: min(visit.end, window.end))
            var nearest: (index: Int, meters: Double)?
            for (i, group) in groups.enumerated() {
                let meters = group.position.meters(to: visit.position)
                if meters <= mergeMeters, meters < nearest?.meters ?? .infinity {
                    nearest = (i, meters)
                }
            }
            if let i = nearest?.index {
                groups[i].intervals.append(clipped)
                if groups[i].kind == .other { groups[i].kind = visit.kind }
            } else {
                groups.append(
                    Group(
                        position: visit.position, firstStart: visit.start, kind: visit.kind,
                        intervals: [clipped]))
            }
        }
        return groups.map {
            PlannedPlace(
                position: $0.position, kind: $0.kind, firstStart: $0.firstStart,
                seconds: unionLength($0.intervals))
        }
    }

    /// The length of the union of `intervals`: time seen twice counts once.
    private static func unionLength(_ intervals: [DateInterval]) -> TimeInterval {
        var total: TimeInterval = 0
        var current: DateInterval?
        for interval in intervals.sorted(by: { $0.start < $1.start }) {
            if let run = current, interval.start <= run.end {
                current = DateInterval(start: run.start, end: max(run.end, interval.end))
            } else {
                total += current?.duration ?? 0
                current = interval
            }
        }
        return total + (current?.duration ?? 0)
    }

    /// The `maxPlaces` places with the most time (a tie: the earlier first start), by first start.
    private static func keep(_ places: [PlannedPlace]) -> [PlannedPlace] {
        let ranked = places.enumerated().sorted { a, b in
            if a.element.seconds != b.element.seconds { return a.element.seconds > b.element.seconds }
            if a.element.firstStart != b.element.firstStart {
                return a.element.firstStart < b.element.firstStart
            }
            return a.offset < b.offset
        }
        return ranked.prefix(maxPlaces)
            .sorted { ($0.element.firstStart, $0.offset) < ($1.element.firstStart, $1.offset) }
            .map(\.element)
    }
}

// MARK: The day's visits

/// Visits in start order, with a binary search for the ones that overlap a window.
private struct VisitIndex {
    private let visits: [TimelineVisit]
    private let longest: TimeInterval

    /// Keeps only visits that count (design §5.3): at least 20 minutes, probability 0.5 or more.
    /// `TimelineReader` already drops the others; this keeps the rule for any caller.
    init(_ all: [TimelineVisit]) {
        visits = all.filter {
            $0.end.timeIntervalSince($0.start) >= TimelineReader.minimumDuration
                && $0.probability >= TimelineReader.minimumProbability
        }
        .sorted {
            ($0.start, $0.end, $0.position.latitude, $0.position.longitude)
                < ($1.start, $1.end, $1.position.latitude, $1.position.longitude)
        }
        longest = visits.map { $0.end.timeIntervalSince($0.start) }.max() ?? 0
    }

    /// The visits with `start < window.end && end > window.start`, in start order.
    func visits(overlapping window: DateInterval) -> [TimelineVisit] {
        // A visit that ends after window.start started after window.start - longest.
        let low = firstIndex(startingAtOrAfter: window.start.addingTimeInterval(-longest))
        let high = firstIndex(startingAtOrAfter: window.end)
        guard low < high else { return [] }
        return visits[low..<high].filter { $0.end > window.start }
    }

    private func firstIndex(startingAtOrAfter date: Date) -> Int {
        var low = 0
        var high = visits.count
        while low < high {
            let mid = (low + high) / 2
            if visits[mid].start < date { low = mid + 1 } else { high = mid }
        }
        return low
    }
}

// MARK: Journal names (Decision 8)

/// Every named place of the journal: not empty after trimming, not a fallback name (in any case).
private struct JournalNames {
    private let places: [(position: GeoPosition, name: PlaceName)]

    init(_ entries: [Entry]) {
        places = entries.flatMap(\.places).compactMap { place in
            let trimmed = place.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                !PlacePlanner.fallbackNames.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame })
            else { return nil }
            return (
                GeoPosition(latitude: place.latitude, longitude: place.longitude),
                PlaceName(name: place.name, address: place.address)
            )
        }
    }

    /// The nearest named place within 150 m (a tie: the first in journal order).
    func nearest(to position: GeoPosition) -> PlaceName? {
        var best: (name: PlaceName, meters: Double)?
        for place in places {
            let meters = place.position.meters(to: position)
            if meters <= PlacePlanner.mergeMeters, meters < best?.meters ?? .infinity {
                best = (place.name, meters)
            }
        }
        return best?.name
    }
}
