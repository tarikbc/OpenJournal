import Foundation

@testable import OpenJournalCore

// Small builders shared by the Core test suites: journal days, points, Immich asset ids and entries. Suites use these
// instead of copies of their own.

// MARK: Journal days

/// The journal day "yyyy-MM-dd"; stops the run for a text that is not a day.
func d(_ text: String) -> CalendarDay {
    guard let day = CalendarDay(text) else { preconditionFailure("not a day: \(text)") }
    return day
}

/// The day strings from `first` through `last`, without the days in `except`.
func daily(_ first: String, _ last: String, except: Set<String> = []) -> [String] {
    var days: [String] = []
    var day = d(first)
    while day <= d(last) {
        if !except.contains(day.text) { days.append(day.text) }
        day = day.adding(days: 1)
    }
    return days
}

// MARK: Points

/// A point in São Paulo. Test points are measured from it.
let P = GeoPoint(latitude: -23.5617, longitude: -46.6917)

/// `point` moved `meters` north (111,195 m per degree of latitude).
func north(_ point: GeoPoint, _ meters: Double) -> GeoPoint {
    GeoPoint(latitude: point.latitude + meters / 111_195, longitude: point.longitude)
}

// MARK: Entries

/// A made-up Immich asset id (a valid UUID) for `n`.
func aid(_ n: Int) -> String {
    String(format: "6f1c2a50-%04d-4a8e-9c1d-%012d", n, n)
}

/// The Immich link of asset `aid(n)`.
func photo(_ n: Int) -> MediaLink {
    .immich(assetId: aid(n))
}

/// A photo still on the iPhone only (no Immich id yet).
func pendingPhoto(_ n: Int) -> MediaLink {
    .pending(
        PendingPhoto(
            localIdentifier: "local-\(n)", sha1Base64: "c2hhMS0\(n)",
            capturedAt: Date(timeIntervalSince1970: 1_797_000_000), pixelWidth: 4032, pixelHeight: 3024))
}

/// A place named `name` at `point`.
func place(_ name: String, at point: GeoPoint, source: PlaceSource = .search) -> Place {
    Place(name: name, latitude: point.latitude, longitude: point.longitude, source: source)
}

/// An entry on `day` with `media` (photos, in this order) and `places`.
func entry(
    _ day: String, media: [MediaLink] = [], places: [Place] = [], conflictOf: UUID? = nil, id: UUID = UUID()
) -> Entry {
    Entry(
        id: id, day: day, timeZone: "America/Sao_Paulo", createdAt: Date(timeIntervalSince1970: 1_797_000_000),
        updatedAt: Date(timeIntervalSince1970: 1_797_000_000), body: "",
        media: media.map { MediaRef(link: $0, type: .photo) }, places: places, conflictOf: conflictOf)
}
