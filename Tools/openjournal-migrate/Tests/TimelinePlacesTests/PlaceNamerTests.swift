import CoreLocation
import Foundation
import MapKit
import OpenJournalCore
import Testing

@testable import TimelinePlaces

private let base = GeoPosition(latitude: -23.5617, longitude: -46.6917)
private let park = PlaceName(name: "Ibirapuera Park", address: "Vila Mariana, São Paulo")

/// The `i`th point of a line of points 10 km apart: each needs its own lookup.
private func far(_ i: Int) -> GeoPosition { base.moved(northMeters: Double(i) * 10_000) }

private func planned(_ position: GeoPosition, kind: PlaceKind = .other, journal: PlaceName? = nil)
    -> PlannedPlace
{
    PlannedPlace(
        position: position, kind: kind, firstStart: date("2026-03-02T12:00:00Z"), seconds: 3600,
        journalName: journal)
}

/// One entry for each list of places, with counts that match the places.
private func plan(_ entries: [[PlannedPlace]]) -> PlacesPlan {
    let plans = entries.enumerated().map { i, places in
        EntryPlan(
            entryId: UUID(), day: "2026-03-\(String(format: "%02d", i % 28 + 1))",
            timeZone: "America/Sao_Paulo", places: places)
    }
    let all = entries.flatMap { $0 }
    let journal = all.filter { $0.journalName != nil }.count
    return PlacesPlan(
        entries: plans,
        counts: PlanCounts(
            entries: plans.count, unreadable: 0, withPlaces: 0, toChange: plans.count, noVisits: 0,
            badDayOrZone: 0, places: all.count, journalNames: journal, toName: all.count - journal))
}

private func migration(_ name: PlaceName, at position: GeoPosition) -> Place {
    Place(
        name: name.name, address: name.address, latitude: position.latitude,
        longitude: position.longitude, source: .migration)
}

@Test func appleNameWhenNoJournalName() async throws {
    let clock = FakeClock()
    let geocoder = FakeGeocoder([(base, park)], clock: clock)
    let named = try await PlaceNamer(geocoder: geocoder, clock: clock.clock).name(plan([[planned(base)]]))

    #expect(named.edits.map(\.places) == [[migration(park, at: base)]])
    #expect(named.counts == NamingCounts(journal: 0, apple: 1, homeOrWork: 0, fallback: 0, lookups: 1))
    #expect(await geocoder.calls == [base])
}

@Test func homeWorkThenFallback() async throws {
    let clock = FakeClock()
    let geocoder = FakeGeocoder(clock: clock)
    let places = [planned(far(0), kind: .home), planned(far(1), kind: .work), planned(far(2))]
    let named = try await PlaceNamer(geocoder: geocoder, clock: clock.clock).name(plan([places]))

    #expect(named.edits.first?.places.map(\.name) == ["Home", "Work", "Visited place"])
    #expect(named.edits.first?.places.map(\.address) == [nil, nil, nil])
    #expect(named.counts == NamingCounts(journal: 0, apple: 0, homeOrWork: 2, fallback: 1, lookups: 3))
    #expect(PlaceNamer.homeName == "Home" && PlaceNamer.workName == "Work")
    #expect(PlaceNamer.fallbackName == "Visited place")
}

@Test func journalNamesAreNotLookedUp() async throws {
    let clock = FakeClock()
    let geocoder = FakeGeocoder([(base, park)], clock: clock)
    let cafe = PlaceName(name: "Café", address: "Rua Augusta")
    let mine = PlaceName(name: "My corner")
    let places = [planned(base, journal: cafe), planned(far(1), kind: .home, journal: mine)]
    let named = try await PlaceNamer(geocoder: geocoder, clock: clock.clock).name(plan([places]))

    #expect(await geocoder.calls.isEmpty)
    #expect(clock.sleeps.isEmpty)
    #expect(named.edits.first?.places == [migration(cafe, at: base), migration(mine, at: far(1))])
    #expect(named.counts == NamingCounts(journal: 2, apple: 0, homeOrWork: 0, fallback: 0, lookups: 0))
}

@Test func atMostOneRequestPerSecond() async throws {
    let clock = FakeClock()
    let geocoder = FakeGeocoder(defaultName: park, clock: clock)
    let places = [planned(far(0)), planned(far(1)), planned(far(2))]
    _ = try await PlaceNamer(geocoder: geocoder, clock: clock.clock).name(plan([places]))

    #expect(await geocoder.times == [.zero, .seconds(1), .seconds(2)])
    #expect(clock.sleeps == [.seconds(1), .seconds(1)])
    #expect(PlaceNamer.minimumInterval == .seconds(1))
}

@Test func nearbyPointsShareOneLookup() async throws {
    let clock = FakeClock()
    let geocoder = FakeGeocoder([(base, park)], clock: clock)
    let near = base.moved(northMeters: 100)
    let named = try await PlaceNamer(geocoder: geocoder, clock: clock.clock)
        .name(plan([[planned(base)], [planned(near)]]))

    #expect(await geocoder.calls == [base])
    #expect(named.edits.map(\.places) == [[migration(park, at: base)], [migration(park, at: near)]])
    #expect(named.counts.apple == 2)
    #expect(named.counts.lookups == 1)
}

@Test func emptyAppleNameIsNoName() async throws {
    let clock = FakeClock()
    let geocoder = FakeGeocoder(
        [(far(0), PlaceName(name: " \n ", address: "Somewhere")), (far(1), PlaceName(name: ""))],
        clock: clock)
    let places = [planned(far(0), kind: .work), planned(far(1))]
    let named = try await PlaceNamer(geocoder: geocoder, clock: clock.clock).name(plan([places]))

    #expect(named.edits.first?.places == [
        migration(PlaceName(name: "Work"), at: far(0)),
        migration(PlaceName(name: "Visited place"), at: far(1)),
    ])
    #expect(named.counts == NamingCounts(journal: 0, apple: 0, homeOrWork: 1, fallback: 1, lookups: 2))
}

@Test func failureIsRetriedThenStops() async throws {
    #expect(PlaceNamer.retryWaits == [.seconds(10), .seconds(60), .seconds(300)])

    // One failure: wait 10 s, ask again, and the place is named.
    do {
        let clock = FakeClock()
        let geocoder = FakeGeocoder([(base, park)], failingCalls: [1], clock: clock)
        let named = try await PlaceNamer(geocoder: geocoder, clock: clock.clock)
            .name(plan([[planned(base)]]))
        #expect(clock.sleeps == [.seconds(10)])
        #expect(await geocoder.times == [.zero, .seconds(10)])
        #expect(named.edits.map(\.places) == [[migration(park, at: base)]])
        #expect(named.counts == NamingCounts(journal: 0, apple: 1, homeOrWork: 0, fallback: 0, lookups: 1))
    }

    // Four failures on one point: the run stops; one point was answered before it.
    do {
        let clock = FakeClock()
        let geocoder = FakeGeocoder([(base, park)], failingAt: far(1), clock: clock)
        let places = [planned(base), planned(far(1)), planned(far(2))]
        await #expect(throws: NamingError.geocoderUnavailable(lookups: 1)) {
            try await PlaceNamer(geocoder: geocoder, clock: clock.clock).name(plan([places]))
        }
        #expect(await geocoder.calls == [base, far(1), far(1), far(1), far(1)])
        #expect(clock.sleeps == [.seconds(1), .seconds(10), .seconds(60), .seconds(300)])
    }

    // A cancellation is thrown at once: no wait, no second call.
    do {
        let clock = FakeClock()
        let geocoder = FakeGeocoder(failsAll: true, error: CancellationError(), clock: clock)
        await #expect(throws: CancellationError.self) {
            try await PlaceNamer(geocoder: geocoder, clock: clock.clock).name(plan([[planned(base)]]))
        }
        #expect(await geocoder.calls.count == 1)
        #expect(clock.sleeps.isEmpty)
    }
}

@Test func placesAreMigrationInPlanOrder() async throws {
    let clock = FakeClock()
    let geocoder = FakeGeocoder([(far(1), park)], clock: clock)
    let cafe = PlaceName(name: "Café", address: "Rua Augusta")
    let original = plan([
        [planned(far(0), journal: cafe), planned(far(1)), planned(far(2), kind: .home)],
        [planned(far(3))],
    ])
    let named = try await PlaceNamer(geocoder: geocoder, clock: clock.clock).name(original)

    #expect(named.edits.map(\.entryId) == original.entries.map(\.entryId))
    #expect(named.edits.map(\.day) == original.entries.map(\.day))
    #expect(named.edits.map(\.timeZone) == original.entries.map(\.timeZone))
    #expect(named.edits == [
        EntryEdit(
            entryId: original.entries[0].entryId, day: original.entries[0].day,
            timeZone: original.entries[0].timeZone,
            places: [
                migration(cafe, at: far(0)), migration(park, at: far(1)),
                migration(PlaceName(name: "Home"), at: far(2)),
            ]),
        EntryEdit(
            entryId: original.entries[1].entryId, day: original.entries[1].day,
            timeZone: original.entries[1].timeZone,
            places: [migration(PlaceName(name: "Visited place"), at: far(3))]),
    ])
    #expect(named.edits.flatMap(\.places).allSatisfy { $0.source == .migration })
    #expect(await geocoder.calls == [far(1), far(2), far(3)])
}

@Test func lookupPointsMatchesTheCommit() async throws {
    let clock = FakeClock()
    let geocoder = FakeGeocoder(defaultName: park, clock: clock)
    let cafe = PlaceName(name: "Café")
    let original = plan([
        [planned(base), planned(base.moved(northMeters: 140)), planned(far(1), journal: cafe)],
        [planned(base.moved(northMeters: 60)), planned(far(2)), planned(far(2).moved(northMeters: 200))],
        [planned(far(3), journal: cafe)],
        [planned(far(1)), planned(far(2).moved(northMeters: 120))],
    ])
    let named = try await PlaceNamer(geocoder: geocoder, clock: clock.clock).name(original)

    // base (+60 m, +140 m share it), far(2) (+120 m shares it), far(2)+200 m, far(1).
    #expect(PlaceNamer.lookupPoints(original) == 4)
    let calls = await geocoder.calls.count
    #expect(PlaceNamer.lookupPoints(original) == calls)
    #expect(named.counts.lookups == 4)
    #expect(named.counts.apple == 7)
    #expect(named.counts.journal == 2)
}

@Test func progressEvery50() async throws {
    let clock = FakeClock()
    let geocoder = FakeGeocoder(clock: clock)
    let lines = Lines()
    let cafe = PlaceName(name: "Café")
    var places = (0..<120).map { planned(far($0)) }
    places.insert(planned(base.moved(northMeters: -50_000), journal: cafe), at: 30)
    places.insert(planned(base.moved(northMeters: -60_000), journal: cafe), at: 70)
    let entries = stride(from: 0, to: places.count, by: 5).map { Array(places[$0..<min($0 + 5, places.count)]) }
    _ = try await PlaceNamer(geocoder: geocoder, clock: clock.clock, progress: { lines.add($0) })
        .name(plan(entries))

    #expect(lines.all == ["Named 50 of 120 places", "Named 100 of 120 places"])
    #expect(PlaceNamer.progressEvery == 50)
}

@Test func linesAreExact() {
    let counts = NamingCounts(journal: 3, apple: 812, homeOrWork: 4, fallback: 1, lookups: 640)
    #expect(counts.line
        == "Names: 3 from your journal, 812 from Apple, 4 Home or Work, 1 \"Visited place\" (640 Apple lookups).")

    let cafe = PlaceName(name: "Café")
    let original = plan([
        [planned(base, journal: cafe), planned(far(1))],
        [planned(far(1).moved(northMeters: 100)), planned(far(2))],
    ])
    #expect(PlaceNamer.dryRunLine(original)
        == "Names: 1 from your journal; 3 need a name from Apple (2 lookups on --commit, at most 1 a second).")
    #expect(PlaceNamer.progressLine(50, of: 820) == "Named 50 of 820 places")
}

/// Ruling P4 (a): "no result" from MapKit or Core Location is no name, not a failure.
@Test func noResultErrorsMeanNoName() {
    #expect(AppleGeocoder.isNoResult(CLError(.geocodeFoundNoResult)))
    #expect(AppleGeocoder.isNoResult(MKError(.placemarkNotFound)))
    #expect(AppleGeocoder.isNoResult(NSError(domain: kCLErrorDomain, code: CLError.geocodeFoundNoResult.rawValue)))
    #expect(!AppleGeocoder.isNoResult(CLError(.network)))
    #expect(!AppleGeocoder.isNoResult(MKError(.loadingThrottled)))
    #expect(!AppleGeocoder.isNoResult(MKError(.serverFailure)))
    #expect(!AppleGeocoder.isNoResult(URLError(.notConnectedToInternet)))
    // Wrapped one level in another domain's error (`NSUnderlyingErrorKey`).
    func wrapping(_ underlying: any Error) -> NSError {
        NSError(domain: "GEOErrorDomain", code: -8, userInfo: [NSUnderlyingErrorKey: underlying as NSError])
    }
    #expect(AppleGeocoder.isNoResult(wrapping(CLError(.geocodeFoundNoResult))))
    #expect(AppleGeocoder.isNoResult(wrapping(MKError(.placemarkNotFound))))
    #expect(!AppleGeocoder.isNoResult(wrapping(CLError(.network))))
    #expect(!AppleGeocoder.isNoResult(wrapping(MKError(.serverFailure))))
    #expect(!AppleGeocoder.isNoResult(NSError(domain: "GEOErrorDomain", code: -8)))
}
