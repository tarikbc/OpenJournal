import CoreLocation
import MapKit
import OpenJournalCore
import SwiftUI

/// What the entry map shows: a row per valid place of the entry (its name and address); for an entry with no valid
/// place, a row per spot where its Immich photos were taken (`JournalMap.photoSpots`, every spot, photos within 200 m
/// together). Points and names stay in memory.
struct EntryMapContent: Equatable {
    struct Row: Equatable, Identifiable {
        enum Kind: Equatable { case place, photo }

        /// The row's position in `rows`.
        let id: Int
        let kind: Kind
        let title: String
        let detail: String?
        let point: GeoPoint
    }

    let rows: [Row]

    static let photoTitle = "Photo location"

    init(entry: Entry, positions: [String: GeoPoint]) {
        let places = JournalMap.validPlaces(of: entry)
        if !places.isEmpty {
            rows = places.enumerated().map { index, place in
                Row(
                    id: index, kind: .place, title: place.name, detail: EntryMapCard.address(of: place),
                    point: GeoPoint(latitude: place.latitude, longitude: place.longitude))
            }
        } else {
            rows = JournalMap.photoSpots(of: entry, positions: positions, limit: nil).enumerated().map { index, spot in
                Row(
                    id: index, kind: .photo, title: Self.photoTitle, detail: Self.photoText(spot.photoCount),
                    point: spot.point)
            }
        }
    }

    /// What VoiceOver says for a row's "Open in Maps": "Open Casa in Maps"; for photo spots, which spot ("Open photo
    /// location 2 in Maps") when the entry has more than one.
    static func openLabel(for row: Row, in rows: [Row]) -> String {
        switch row.kind {
        case .place:
            return "Open \(row.title) in Maps"
        case .photo:
            let spots = rows.filter { $0.kind == .photo }
            guard spots.count > 1, let index = spots.firstIndex(where: { $0.id == row.id }) else {
                return "Open photo location in Maps"
            }
            return "Open photo location \(index + 1) in Maps"
        }
    }

    /// "1 photo", "3 photos".
    static func photoText(_ count: Int) -> String {
        count == 1 ? "1 photo" : "\(count) photos"
    }
}

/// The reading view's map card: the entry's first valid place, or, for an entry with no valid place, where its photos
/// were taken. Either card opens the entry map.
enum EntryMapCard: Equatable {
    case place(Place)
    /// `point`: the first photo spot; `count`: the number of spots.
    case photos(point: GeoPoint, count: Int)

    /// Nil when the entry has no valid place and no photo with a position (yet).
    static func card(for entry: Entry, positions: [String: GeoPoint]) -> EntryMapCard? {
        if let place = JournalMap.validPlaces(of: entry).first {
            return .place(place)
        }
        let spots = JournalMap.photoSpots(of: entry, positions: positions, limit: nil)
        guard let first = spots.first else { return nil }
        return .photos(point: first.point, count: spots.count)
    }

    /// Where the card's map tile is.
    var point: GeoPoint {
        switch self {
        case .place(let place): GeoPoint(latitude: place.latitude, longitude: place.longitude)
        case .photos(let point, _): point
        }
    }

    var title: String {
        switch self {
        case .place(let place): place.name
        case .photos: "Places from photos"
        }
    }

    /// The address, or "1 place", "3 places".
    var detail: String? {
        switch self {
        case .place(let place): Self.address(of: place)
        case .photos(_, let count): count == 1 ? "1 place" : "\(count) places"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .place: (["Place", title] + [detail].compactMap { $0 }).joined(separator: ", ")
        case .photos: "\(title), \(detail ?? "")"
        }
    }

    var identifier: String {
        switch self {
        case .place: "entryPlaceCard"
        case .photos: "entryPhotoPlacesCard"
        }
    }

    /// The place's address; nil when it has none or a blank one.
    static func address(of place: Place) -> String? {
        guard let address = place.address?.trimmingCharacters(in: .whitespacesAndNewlines), !address.isEmpty else {
            return nil
        }
        return address
    }
}

/// "Open in Maps": Apple Maps gets the one place chosen, its name and its point, and nothing else (no address, no
/// entry, no other place).
enum MapsLink {
    static func item(name: String, point: GeoPoint) -> MKMapItem {
        let item = MKMapItem(location: CLLocation(latitude: point.latitude, longitude: point.longitude), address: nil)
        item.name = name
        return item
    }

    @MainActor static func open(name: String, point: GeoPoint) {
        item(name: name, point: point).openInMaps(launchOptions: nil)
    }
}

/// What the reading view and the entry map ask `PhotoPositions` to read for an entry: its media, when it has no valid
/// place and links Immich photos. A new store (a new Immich key) reads again.
struct EntryPhotoRead: Equatable {
    let media: [MediaRef]
    let store: PhotoPositions

    /// Nil when there is nothing to read, or no store (the journal is locked).
    @MainActor init?(entry: Entry, store: PhotoPositions?) {
        guard let store, JournalMap.validPlaces(of: entry).isEmpty,
            entry.media.contains(where: { if case .immich = $0.link { true } else { false } })
        else { return nil }
        media = entry.media
        self.store = store
    }

    static func == (lhs: EntryPhotoRead, rhs: EntryPhotoRead) -> Bool {
        lhs.media == rhs.media && lhs.store === rhs.store
    }
}

/// The entry map (G1), from the reading view's map card: a map with a pin per row of `EntryMapContent`, and under it
/// the rows, each with "Open in Maps". For an entry with no valid place, the open journal's `PhotoPositions` reads
/// where its photos were taken (in memory only).
struct EntryMapView: View {
    let entryID: UUID
    let repository: JournalRepository

    @Environment(\.photoPositions) private var positions
    /// The photo read that ended on this page.
    @State private var readDone: EntryPhotoRead?

    /// The part of the page's height the map takes.
    static let mapShare: CGFloat = 0.45
    /// The map's first region is this many times the span of the pins, so their names fit.
    static let regionMargin = 2.0
    /// The smallest span of the first region, in degrees (about 1 km): one pin shows its streets.
    static let minimumSpan = 0.01
    /// The empty page's text.
    static let noPlaceText = "This entry has no place."
    /// The empty page's text when the photo read ran and Immich was unavailable: the photos may have places.
    static let immichEmptyText = "This entry has no place. Photo places need Immich."

    /// The empty page's text: `immichEmptyText` when the entry has Immich photos to read (`read`) and the store could
    /// not read them; else `noPlaceText`.
    static func emptyText(read: EntryPhotoRead?, state: PhotoPositions.State?) -> String {
        read != nil && state == .unavailable ? immichEmptyText : noPlaceText
    }

    /// The map's first region: every pin with room around it, at least `minimumSpan` across. Nil (the system frames
    /// the pins) for no pin, or pins on both sides of the 180° meridian.
    static func region(for points: [GeoPoint]) -> MKCoordinateRegion? {
        let latitudes = points.map(\.latitude)
        let longitudes = points.map(\.longitude)
        guard let south = latitudes.min(), let north = latitudes.max(), let west = longitudes.min(),
            let east = longitudes.max(), east - west <= 180
        else { return nil }
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: (south + north) / 2, longitude: (west + east) / 2),
            span: MKCoordinateSpan(
                latitudeDelta: min(max((north - south) * regionMargin, minimumSpan), 170),
                longitudeDelta: min(max((east - west) * regionMargin, minimumSpan), 360)))
    }

    private var entry: Entry? {
        repository.entries.first { $0.id == entryID }
    }

    var body: some View {
        Group {
            if let entry {
                content(entry)
            } else {
                EntryDeletedView()
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Places")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func content(_ entry: Entry) -> some View {
        let rows = EntryMapContent(entry: entry, positions: positions?.positions ?? [:]).rows
        let read = EntryPhotoRead(entry: entry, store: positions)
        return Group {
            if !rows.isEmpty {
                GeometryReader { proxy in
                    VStack(spacing: 0) {
                        map(rows)
                            .frame(height: (proxy.size.height * Self.mapShare).rounded())
                        List(rows) { row in
                            EntryMapRowView(row: row, openLabel: EntryMapContent.openLabel(for: row, in: rows))
                        }
                        .listStyle(.insetGrouped)
                    }
                }
            } else if read != nil, readDone != read {
                ProgressView("Finding photo places…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "No places", systemImage: "map",
                    description: Text(Self.emptyText(read: read, state: positions?.state)))
            }
        }
        .task(id: read) {
            guard let read, let positions else { return }
            await positions.load([entry])
            if !Task.isCancelled { readDone = read }
        }
    }

    private func map(_ rows: [EntryMapContent.Row]) -> some View {
        let region = Self.region(for: rows.map(\.point))
        return Map(initialPosition: region.map { .region($0) } ?? .automatic) {
            ForEach(rows) { row in
                Marker(
                    row.title, systemImage: row.kind == .place ? "mappin" : "photo",
                    coordinate: CLLocationCoordinate2D(latitude: row.point.latitude, longitude: row.point.longitude))
                .tint(Color.accentColor)
            }
        }
        .mapStyle(.standard(pointsOfInterest: .excludingAll))
        // Spots found after the page opened: the map starts again on every pin.
        .id(rows.map(\.point))
        .accessibilityIdentifier("entryMap")
    }
}

/// One row of the entry map: the title, the detail, and "Open in Maps". At accessibility text sizes the button goes
/// under the text.
private struct EntryMapRowView: View {
    let row: EntryMapContent.Row
    /// VoiceOver's name for the button (`EntryMapContent.openLabel(for:in:)`).
    let openLabel: String

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout =
            dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            HStack(spacing: 12) {
                Image(systemName: row.kind == .place ? "mappin.circle.fill" : "photo.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                        .font(.body.weight(.semibold))
                    if let detail = row.detail {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button("Open in Maps") { MapsLink.open(name: row.title, point: row.point) }
                .buttonStyle(.bordered)
                .accessibilityLabel(openLabel)
                // Voice Control: "Tap Open in Maps" (the button's text) works too.
                .accessibilityInputLabels(["Open in Maps", openLabel])
                .accessibilityIdentifier("openInMapsButton")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("entryMapRow")
    }
}
