import Foundation
import MapKit
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The entry map (G1): a row per valid place of the entry, or per photo spot when it has no valid place; the reading
/// view's map card; and the one place that "Open in Maps" gives to Apple Maps.
@MainActor
struct EntryMapTests {
    private let praiaPoint = north(P, 50_000)
    private var casa: Place {
        Place(name: "Casa", address: "Pinheiros", latitude: P.latitude, longitude: P.longitude, source: .search)
    }
    private var praia: Place {
        Place(name: "Praia", latitude: praiaPoint.latitude, longitude: praiaPoint.longitude, source: .search)
    }
    /// A broken GPS tag: not a place on the map.
    private let atZero = Place(name: "Zero", address: "Sea", latitude: 0, longitude: 0, source: .photo)

    @Test func placeRows() {
        // The photos have positions, but the entry has places: only the places show.
        let entry = mapEntry("2026-12-01", photos: [1], places: [casa, atZero, praia])
        let content = EntryMapContent(entry: entry, positions: [aid(1): north(P, 9_000)])
        #expect(content.rows.map(\.title) == ["Casa", "Praia"])
        #expect(content.rows.map(\.detail) == ["Pinheiros", nil])
        #expect(content.rows.map(\.kind) == [.place, .place])
        #expect(content.rows.map(\.point) == [P, praiaPoint])
        #expect(Set(content.rows.map(\.id)).count == 2)

        // A blank address shows no detail.
        var blank = casa
        blank.address = "  "
        let other = EntryMapContent(entry: mapEntry("2026-12-01", places: [blank]), positions: [:])
        #expect(other.rows.map(\.detail) == [nil])
    }

    @Test func photoRowsWhenNoPlaces() {
        // Five photos at four spots: photos 1 and 2 are 150 m apart. Every spot shows (no 3-pin limit).
        let positions = [
            aid(1): P, aid(2): north(P, 150), aid(3): north(P, 5_000), aid(4): north(P, 10_000),
            aid(5): north(P, 20_000),
        ]
        let entry = mapEntry("2026-12-01", photos: [1, 2, 3, 4, 5])
        let content = EntryMapContent(entry: entry, positions: positions)
        #expect(content.rows.count == 4)
        #expect(content.rows.allSatisfy { $0.kind == .photo })
        #expect(content.rows.allSatisfy { $0.title == "Photo location" })
        #expect(content.rows.map(\.detail) == ["2 photos", "1 photo", "1 photo", "1 photo"])
        #expect(content.rows.map(\.point) == [P, north(P, 5_000), north(P, 10_000), north(P, 20_000)])
        #expect(Set(content.rows.map(\.id)).count == 4)

        // A place at 0,0 is no place: the photos show.
        let atSea = mapEntry("2026-12-01", photos: [1, 2, 3, 4, 5], places: [atZero])
        #expect(EntryMapContent(entry: atSea, positions: positions) == content)

        #expect(EntryMapContent.photoText(1) == "1 photo")
        #expect(EntryMapContent.photoText(12) == "12 photos")
    }

    /// VoiceOver: each "Open in Maps" button says which place it opens; photo spots get a number when there are
    /// several.
    @Test func openInMapsLabels() {
        let places = EntryMapContent(entry: mapEntry("2026-12-01", places: [casa, praia]), positions: [:]).rows
        #expect(
            places.map { EntryMapContent.openLabel(for: $0, in: places) } == ["Open Casa in Maps", "Open Praia in Maps"])

        let positions = [aid(1): P, aid(2): north(P, 5_000)]
        let spots = EntryMapContent(entry: mapEntry("2026-12-01", photos: [1, 2]), positions: positions).rows
        #expect(
            spots.map { EntryMapContent.openLabel(for: $0, in: spots) }
                == ["Open photo location 1 in Maps", "Open photo location 2 in Maps"])
        let one = EntryMapContent(entry: mapEntry("2026-12-01", photos: [1]), positions: positions).rows
        #expect(one.map { EntryMapContent.openLabel(for: $0, in: one) } == ["Open photo location in Maps"])
    }

    @Test func noRows() {
        #expect(EntryMapContent(entry: mapEntry("2026-12-01"), positions: [:]).rows.isEmpty)
        // Photos with no position yet (or none in Immich), and a place at 0,0.
        let entry = mapEntry("2026-12-01", photos: [1, 2], places: [atZero])
        #expect(EntryMapContent(entry: entry, positions: [aid(9): P]).rows.isEmpty)
    }

    @Test func cardChoice() {
        let positions = [aid(1): P, aid(2): north(P, 100), aid(3): north(P, 5_000)]

        // The first valid place, also when a place at 0,0 comes first; photos do not count then.
        let placed = mapEntry("2026-12-01", photos: [1, 2, 3], places: [atZero, casa, praia])
        let place = EntryMapCard.card(for: placed, positions: positions)
        #expect(place == .place(casa))
        #expect(place?.title == "Casa")
        #expect(place?.detail == "Pinheiros")
        #expect(place?.point == P)
        #expect(place?.accessibilityLabel == "Place, Casa, Pinheiros")
        #expect(place?.identifier == "entryPlaceCard")
        #expect(EntryMapCard.place(praia).accessibilityLabel == "Place, Praia")
        // The other places are chips: the place at 0,0 too (a name with no map), not the card's place.
        #expect(EntryView.otherPlaces(placed.places, card: place) == [atZero, praia])

        // No valid place: the first photo spot, and the number of spots.
        let unplaced = mapEntry("2026-12-01", photos: [1, 2, 3], places: [atZero])
        let photos = EntryMapCard.card(for: unplaced, positions: positions)
        #expect(photos == .photos(point: P, count: 2))
        #expect(photos?.title == "Places from photos")
        #expect(photos?.detail == "2 places")
        #expect(photos?.accessibilityLabel == "Places from photos, 2 places")
        #expect(photos?.identifier == "entryPhotoPlacesCard")
        #expect(EntryView.otherPlaces(unplaced.places, card: photos) == [atZero])
        #expect(EntryMapCard.photos(point: P, count: 1).detail == "1 place")

        // Neither: no card.
        #expect(EntryMapCard.card(for: mapEntry("2026-12-01", photos: [1, 2, 3]), positions: [:]) == nil)
        #expect(EntryMapCard.card(for: mapEntry("2026-12-01", places: [atZero]), positions: positions) == nil)
    }

    /// The empty page names Immich when the entry's photos could not be read: they may have places.
    @Test func emptyTextNamesImmichWhenUnavailable() async {
        let store = PhotoPositions(source: nil)
        let photos = mapEntry("2026-12-01", photos: [1, 2])
        await store.load([photos])
        #expect(store.state == .unavailable)
        let read = EntryPhotoRead(entry: photos, store: store)
        #expect(read != nil)
        #expect(EntryMapView.emptyText(read: read, state: store.state) == EntryMapView.immichEmptyText)
        #expect(EntryMapView.immichEmptyText == "This entry has no place. Photo places need Immich.")

        // Immich answered with no position, or the entry has no Immich photo: no place, and nothing about Immich.
        #expect(EntryMapView.emptyText(read: read, state: .finished) == "This entry has no place.")
        let plain = EntryPhotoRead(entry: mapEntry("2026-12-01"), store: store)
        #expect(plain == nil)
        #expect(EntryMapView.emptyText(read: plain, state: .unavailable) == EntryMapView.noPlaceText)
        // The journal is locked: no store.
        #expect(EntryMapView.emptyText(read: nil, state: nil) == EntryMapView.noPlaceText)
    }

    /// The map opens on every pin with room for their names; one pin shows about 1 km around it, not the closest zoom.
    @Test func mapRegion() throws {
        #expect(EntryMapView.region(for: []) == nil)

        let one = try #require(EntryMapView.region(for: [P]))
        #expect(one.center.latitude == P.latitude && one.center.longitude == P.longitude)
        #expect(one.span.latitudeDelta == 0.01 && one.span.longitudeDelta == 0.01)

        let far = north(P, 50_000)
        let two = try #require(EntryMapView.region(for: [P, far]))
        #expect(abs(two.center.latitude - (P.latitude + far.latitude) / 2) < 1e-9)
        #expect(abs(two.span.latitudeDelta - (far.latitude - P.latitude) * 2) < 1e-9)
        #expect(two.span.longitudeDelta == 0.01)

        // Pins on both sides of the 180° meridian: the system frames them.
        let fiji = GeoPoint(latitude: -17.7, longitude: 178.0)
        let samoa = GeoPoint(latitude: -13.8, longitude: -172.1)
        #expect(EntryMapView.region(for: [fiji, samoa]) == nil)
    }

    @Test func mapsItem() {
        let item = MapsLink.item(name: "Praia", point: P)
        #expect(item.name == "Praia")
        #expect(item.location.coordinate.latitude == P.latitude)
        #expect(item.location.coordinate.longitude == P.longitude)
        // Only the name and the point go to Apple Maps.
        #expect(item.address == nil)
        #expect(item.phoneNumber == nil)
        #expect(item.url == nil)
    }
}
