import Foundation
import OpenJournalCore

/// Turns a point into a place name (rule 2). `AppleGeocoder` is the real one; tests use fakes.
public protocol PlaceGeocoding: Sendable {
    /// The name at `position`; nil when Apple has no name there. Throws when there is no answer now.
    func name(at position: GeoPosition) async throws -> PlaceName?
}

/// Time for the naming run: `now` since the clock started, and a sleep. Tests use a fake.
public struct NamingClock: Sendable {
    /// The time since the clock started.
    public var now: @Sendable () -> Duration
    public var sleep: @Sendable (Duration) async throws -> Void

    public init(
        now: @escaping @Sendable () -> Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.now = now
        self.sleep = sleep
    }

    /// A `ContinuousClock` that starts now.
    public static func live() -> NamingClock {
        let clock = ContinuousClock()
        let start = clock.now
        return NamingClock(now: { clock.now - start }, sleep: { try await clock.sleep(for: $0) })
    }
}

public enum NamingError: Error, Equatable, Sendable {
    /// The geocoder failed on one point after all retries. `lookups`: the points it answered before.
    case geocoderUnavailable(lookups: Int)
}

/// How each place got its name. `journal + apple + homeOrWork + fallback` is the number of places.
public struct NamingCounts: Equatable, Sendable {
    public var journal: Int
    public var apple: Int
    public var homeOrWork: Int
    public var fallback: Int
    /// The points the geocoder answered (requests that did not fail).
    public var lookups: Int

    public init(journal: Int, apple: Int, homeOrWork: Int, fallback: Int, lookups: Int) {
        self.journal = journal
        self.apple = apple
        self.homeOrWork = homeOrWork
        self.fallback = fallback
        self.lookups = lookups
    }

    public var line: String {
        "Names: \(journal) from your journal, \(apple) from Apple, \(homeOrWork) Home or Work, \(fallback) \"Visited place\" (\(lookups) Apple lookups)."
    }
}

/// The new places of one entry, named.
public struct EntryEdit: Equatable, Sendable {
    public var entryId: UUID
    public var day: String
    public var timeZone: String
    public var places: [Place]

    public init(entryId: UUID, day: String, timeZone: String, places: [Place]) {
        self.entryId = entryId
        self.day = day
        self.timeZone = timeZone
        self.places = places
    }
}

public struct NamedPlaces: Equatable, Sendable {
    public var edits: [EntryEdit]
    public var counts: NamingCounts

    public init(edits: [EntryEdit], counts: NamingCounts) {
        self.edits = edits
        self.counts = counts
    }
}

/// Names each planned place (design §5.3): (1) the journal's own name; (2) Apple reverse geocoding,
/// at most 1 request a second, a point within 150 m of a point already looked up takes that answer
/// (Decision 9); (3) "Home" or "Work"; (4) "Visited place". Says no coordinate, name or day.
public struct PlaceNamer: Sendable {
    public static let minimumInterval: Duration = .seconds(1)
    /// The waits before the 2nd, 3rd and 4th request for one point; a 4th failure stops the run.
    public static let retryWaits: [Duration] = [.seconds(10), .seconds(60), .seconds(300)]
    public static let progressEvery = 50
    public static let homeName = "Home", workName = "Work", fallbackName = "Visited place"

    private let geocoder: any PlaceGeocoding
    private let clock: NamingClock
    private let progress: @Sendable (String) -> Void

    public init(
        geocoder: any PlaceGeocoding, clock: NamingClock,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.geocoder = geocoder
        self.clock = clock
        self.progress = progress
    }

    /// Every place of `plan`, in plan order, as `Place(source: .migration)` at the visit's position.
    /// Throws `NamingError.geocoderUnavailable` (no edit is made then) or `CancellationError`.
    public func name(_ plan: PlacesPlan) async throws -> NamedPlaces {
        let total = Self.placesToName(plan)
        var counts = NamingCounts(journal: 0, apple: 0, homeOrWork: 0, fallback: 0, lookups: 0)
        var answers = LookedUp<PlaceName?>()
        var lastRequest: Duration?
        var named = 0
        var edits: [EntryEdit] = []

        for entry in plan.entries {
            var places: [Place] = []
            for planned in entry.places {
                let name: PlaceName
                if let journal = planned.journalName {
                    name = journal
                    counts.journal += 1
                } else {
                    let answer: PlaceName?
                    if let known = answers.answer(near: planned.position) {
                        answer = known
                    } else {
                        answer = try await lookUp(
                            planned.position, lastRequest: &lastRequest, answered: counts.lookups)
                        answers.add(answer, at: planned.position)
                        counts.lookups += 1
                    }
                    if let answer {
                        name = answer
                        counts.apple += 1
                    } else {
                        switch planned.kind {
                        case .home:
                            name = PlaceName(name: Self.homeName)
                            counts.homeOrWork += 1
                        case .work:
                            name = PlaceName(name: Self.workName)
                            counts.homeOrWork += 1
                        case .other:
                            name = PlaceName(name: Self.fallbackName)
                            counts.fallback += 1
                        }
                    }
                    named += 1
                    if named % Self.progressEvery == 0 { progress(Self.progressLine(named, of: total)) }
                }
                places.append(
                    Place(
                        name: name.name, address: name.address, latitude: planned.position.latitude,
                        longitude: planned.position.longitude, source: .migration))
            }
            edits.append(
                EntryEdit(entryId: entry.entryId, day: entry.day, timeZone: entry.timeZone, places: places))
        }
        return NamedPlaces(edits: edits, counts: counts)
    }

    /// The number of requests `name(_:)` makes when none fails.
    public static func lookupPoints(_ plan: PlacesPlan) -> Int {
        var points = LookedUp<Void>()
        for planned in plan.entries.flatMap(\.places) where planned.journalName == nil {
            if points.answer(near: planned.position) == nil { points.add((), at: planned.position) }
        }
        return points.count
    }

    public static func dryRunLine(_ plan: PlacesPlan) -> String {
        let places = plan.entries.reduce(0) { $0 + $1.places.count }
        let toName = placesToName(plan)
        return "Names: \(places - toName) from your journal; \(toName) need a name from Apple (\(lookupPoints(plan)) lookups on --commit, at most 1 a second)."
    }

    public static func progressLine(_ done: Int, of total: Int) -> String {
        "Named \(done) of \(total) places"
    }

    // MARK: Private

    /// The places without a journal name (rules 2–4).
    private static func placesToName(_ plan: PlacesPlan) -> Int {
        plan.entries.reduce(0) { sum, entry in sum + entry.places.count(where: { $0.journalName == nil }) }
    }

    /// One point: wait for the 1 s gap, ask; after a failure wait `retryWaits[i]` and ask again.
    private func lookUp(_ position: GeoPosition, lastRequest: inout Duration?, answered: Int)
        async throws -> PlaceName?
    {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            if let last = lastRequest {
                let wait = last + Self.minimumInterval - clock.now()
                if wait > .zero { try await clock.sleep(wait) }
            }
            lastRequest = clock.now()
            do {
                return Self.cleaned(try await geocoder.name(at: position))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard attempt < Self.retryWaits.count else {
                    throw NamingError.geocoderUnavailable(lookups: answered)
                }
                try await clock.sleep(Self.retryWaits[attempt])
                attempt += 1
            }
        }
    }

    /// A name that is empty after trimming is no name; an empty address is no address.
    private static func cleaned(_ answer: PlaceName?) -> PlaceName? {
        guard let answer else { return nil }
        let name = answer.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let address = answer.address?.trimmingCharacters(in: .whitespacesAndNewlines)
        return PlaceName(name: name, address: address?.isEmpty == false ? address : nil)
    }
}

/// The points looked up in this run, with their answers (memory only).
private struct LookedUp<Answer> {
    private var points: [(position: GeoPosition, answer: Answer)] = []

    var count: Int { points.count }

    /// The answer of the nearest point within 150 m (a tie: the first looked up); nil when none is.
    /// For `Answer == PlaceName?` a found point with no name gives `.some(nil)`.
    func answer(near position: GeoPosition) -> Answer? {
        var best: (answer: Answer, meters: Double)?
        for point in points {
            let meters = point.position.meters(to: position)
            if meters <= PlacePlanner.mergeMeters, meters < best?.meters ?? .infinity {
                best = (point.answer, meters)
            }
        }
        return best?.answer
    }

    mutating func add(_ answer: Answer, at position: GeoPosition) {
        points.append((position, answer))
    }
}
