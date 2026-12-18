import Foundation
import Testing

@testable import OpenJournalCore

/// The journal map: points, clusters, the pins of each entry (its places, else its photo spots) and the entries with no
/// place. Points use `P` and `north(_:_:)` from CoreTestSupport.
struct JournalMapTests {
    /// 10 km and 20 km north of P.
    private let Q = north(P, 10_000)
    private let R = north(P, 20_000)

    // MARK: GeoPoint

    @Test func distanceAndInvalidPoints() {
        #expect(GeoPoint(latitude: 0.0 as Double?, longitude: 0.0) == nil)
        #expect(GeoPoint(latitude: 91 as Double?, longitude: 0) == nil)
        #expect(GeoPoint(latitude: nil, longitude: 1) == nil)
        #expect(GeoPoint(latitude: Double.nan as Double?, longitude: 1) == nil)
        #expect(P.distance(to: north(P, 100)) >= 99 && P.distance(to: north(P, 100)) <= 101)
        // More: the other coordinate missing, out of range, infinite; the edges of the range and a point on the
        // equator (0 only on one side) are valid.
        #expect(GeoPoint(latitude: 1 as Double?, longitude: nil) == nil)
        #expect(GeoPoint(latitude: 0 as Double?, longitude: 181) == nil)
        #expect(GeoPoint(latitude: -91 as Double?, longitude: 0) == nil)
        #expect(GeoPoint(latitude: 1 as Double?, longitude: Double.infinity) == nil)
        #expect(GeoPoint(latitude: -23.5617 as Double?, longitude: -46.6917) == P)
        #expect(GeoPoint(latitude: 90 as Double?, longitude: -180) == GeoPoint(latitude: 90, longitude: -180))
        #expect(GeoPoint(latitude: 0 as Double?, longitude: 1) == GeoPoint(latitude: 0, longitude: 1))
        #expect(P.distance(to: P) == 0)
        let tenKm = P.distance(to: Q)
        #expect(tenKm > 9_990 && tenKm < 10_010 && Q.distance(to: P) == tenKm)
    }

    @Test func clustersJoinTheFirstAnchorWithinRadius() {
        #expect(
            GeoPoint.clusters([P, north(P, 100), north(P, 300), north(P, 250)], within: 200)
                == [
                    GeoCluster(anchor: P, members: [0, 1]),
                    GeoCluster(anchor: north(P, 300), members: [2, 3]),
                ])
        // The first anchor within the radius wins, not the nearest one: 160 m from P, 140 m from the second anchor.
        #expect(
            GeoPoint.clusters([P, north(P, 300), north(P, 160)], within: 200)
                == [GeoCluster(anchor: P, members: [0, 2]), GeoCluster(anchor: north(P, 300), members: [1])])
        // The radius counts (inclusive): two equal points join at 0 m.
        #expect(GeoPoint.clusters([P, P], within: 0) == [GeoCluster(anchor: P, members: [0, 1])])
        #expect(GeoPoint.clusters([], within: 200).isEmpty)
    }

    // MARK: Pins

    @Test func entryPlacesBecomePins() {
        let id = UUID()
        let positions = [aid(1): P, aid(2): north(P, 5_000)]
        let placed = entry(
            "2026-12-01", media: [photo(1), photo(2)], places: [place("Casa", at: P), place("Praia", at: Q)], id: id)
        // A conflict copy is not on the map, also with a place.
        let copy = entry("2026-12-01", places: [place("Copy", at: R)], conflictOf: id)
        let pins = JournalMap.pins(for: [placed, copy], positions: positions, year: nil)
        #expect(pins.map(\.name) == ["Casa", "Praia"])
        #expect(pins.map(\.kind) == [.place, .place])
        #expect(pins.map(\.id) == ["\(id.uuidString)-place-0", "\(id.uuidString)-place-1"])
        #expect(!pins.contains { $0.kind == .photo })
        #expect(pins.map(\.point) == [P, Q] && pins.map(\.photoCount) == [0, 0])
        #expect(pins.allSatisfy { $0.entryID == id && $0.day == "2026-12-01" })
        #expect(JournalMap.validPlaces(of: placed).map(\.name) == ["Casa", "Praia"])
    }

    @Test func photoPinsForEntryWithoutPlaces() {
        let id = UUID()
        let positions = [aid(1): P, aid(2): north(P, 50), aid(3): north(P, 5_000), aid(5): Q, aid(6): R]
        let e = entry("2026-12-01", media: (1...6).map(photo), id: id)
        let spots = JournalMap.photoSpots(of: e, positions: positions, limit: nil)
        #expect(spots.map(\.photoCount) == [2, 1, 1, 1])
        #expect(spots.map(\.point) == [P, north(P, 5_000), Q, R])
        let pins = JournalMap.pins(for: [e], positions: positions, year: nil)
        // Most photos first, ties to the earlier spot; shown in media order.
        #expect(pins.map(\.point) == [P, north(P, 5_000), Q])
        #expect(pins.map(\.photoCount) == [2, 1, 1])
        #expect(pins.allSatisfy { $0.name == nil && $0.kind == .photo && $0.entryID == id && $0.day == "2026-12-01" })
        #expect(pins.map(\.id) == (0..<3).map { "\(id.uuidString)-photo-\($0)" })
        // The limit keeps the spots with the most photos, in media order: here the third spot has the most.
        let crowded = [aid(1): P, aid(2): Q, aid(3): R, aid(4): R, aid(5): north(P, 5_000)]
        #expect(
            JournalMap.photoSpots(of: entry("2026-12-01", media: (1...5).map(photo)), positions: crowded, limit: 2)
                == [PhotoSpot(point: P, photoCount: 1), PhotoSpot(point: R, photoCount: 2)])
        #expect(JournalMap.photoSpots(of: e, positions: positions, limit: 0).isEmpty)
    }

    @Test func invalidPlacesFallBackToPhotos() {
        let e = entry("2026-12-01", media: [photo(1)], places: [place("Sea", at: GeoPoint(latitude: 0, longitude: 0))])
        #expect(JournalMap.validPlaces(of: e).isEmpty)
        let pins = JournalMap.pins(for: [e], positions: [aid(1): P], year: nil)
        #expect(pins.count == 1 && pins.first?.kind == .photo && pins.first?.point == P)
        #expect(pins.first?.photoCount == 1 && pins.first?.name == nil)
        // An out-of-range place drops too; a valid place next to it stays.
        let mixed = entry(
            "2026-12-01", places: [place("Far", at: GeoPoint(latitude: 95, longitude: 0)), place("Casa", at: P)])
        #expect(JournalMap.validPlaces(of: mixed).map(\.name) == ["Casa"])
    }

    // MARK: The "no place" count

    @Test func unplacedCount() {
        let positions = [aid(1): P]
        let original = UUID()
        let entries = [
            entry("2026-12-01", places: [place("Casa", at: P)], id: original),
            entry("2026-12-02", media: [photo(1)]),
            entry("2026-12-03"),
            entry("2026-12-04", media: [photo(2), photo(3)]),
            entry("2026-12-05", media: [pendingPhoto(1)]),
            entry("2026-12-06", places: [place("Sea", at: GeoPoint(latitude: 0, longitude: 0))]),
            entry("2026-12-01", conflictOf: original),
        ]
        #expect(JournalMap.unplacedCount(in: entries, positions: positions, year: nil) == 4)
        // The photo's position is what places the second entry.
        #expect(JournalMap.unplacedCount(in: entries, positions: [:], year: nil) == 5)
    }

    @Test func yearFilter() {
        let a25 = entry("2025-06-01", places: [place("Casa", at: P)])
        let b25 = entry("2025-06-02")
        let a26 = entry("2026-01-10", media: [photo(1)])
        let b26 = entry("2026-01-11")
        let c26 = entry("2026-12-31", media: [photo(2)])
        // A day that is not a date is in no year and not on the map.
        let bad = entry("2026-13-01", places: [place("Casa", at: P)])
        let entries = [a25, b25, a26, b26, c26, bad]
        let positions = [aid(1): Q]
        #expect(JournalMap.pins(for: entries, positions: positions, year: 2025).map(\.entryID) == [a25.id])
        #expect(JournalMap.pins(for: entries, positions: positions, year: 2026).map(\.entryID) == [a26.id])
        #expect(JournalMap.pins(for: entries, positions: positions, year: nil).map(\.entryID) == [a25.id, a26.id])
        #expect(JournalMap.pins(for: entries, positions: positions, year: 2024).isEmpty)
        #expect(JournalMap.unplacedCount(in: entries, positions: positions, year: 2025) == 1)
        #expect(JournalMap.unplacedCount(in: entries, positions: positions, year: 2026) == 2)
        #expect(JournalMap.unplacedCount(in: entries, positions: positions, year: nil) == 3)
    }

    // MARK: Asset ids to read

    @Test func assetsToRead() {
        let original = UUID()
        let entries = [
            entry("2026-12-01", media: [photo(1), photo(2), photo(1)]),
            entry("2026-12-01", media: [photo(3)]),
            entry("2026-12-02", media: [pendingPhoto(1), photo(4)]),
            entry("2026-12-03", media: [photo(5)], places: [place("Casa", at: P)], id: original),
            entry("2026-12-04", media: [photo(6)], conflictOf: original),
        ]
        #expect(
            JournalMap.assetsToRead(in: entries) == ["2026-12-01": [aid(1), aid(2), aid(3)], "2026-12-02": [aid(4)]])
        // Once per day, not once in all: the same photo on two days is read for each day.
        let twoDays = [entry("2026-12-01", media: [photo(1)]), entry("2026-12-02", media: [photo(1)])]
        #expect(JournalMap.assetsToRead(in: twoDays) == ["2026-12-01": [aid(1)], "2026-12-02": [aid(1)]])
    }
}
