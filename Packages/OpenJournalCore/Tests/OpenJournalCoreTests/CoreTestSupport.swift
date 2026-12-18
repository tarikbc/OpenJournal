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

/// The moment "yyyy-MM-dd HH:mm" on the clocks of `zone`; stops the run for a text that is not one.
func moment(_ text: String, zone: String = "America/Sao_Paulo") -> Date {
    let parts = text.split(separator: " ")
    let clock = parts.count == 2 ? parts[1].split(separator: ":").compactMap { Int($0) } : []
    var calendar = Calendar(identifier: .gregorian)
    guard let day = parts.first.flatMap({ CalendarDay(String($0)) }), clock.count == 2,
        let timeZone = TimeZone(identifier: zone)
    else { preconditionFailure("not a moment: \(text) in \(zone)") }
    calendar.timeZone = timeZone
    let components = DateComponents(year: day.year, month: day.month, day: day.day, hour: clock[0], minute: clock[1])
    guard let date = calendar.date(from: components) else { preconditionFailure("not a moment: \(text)") }
    return date
}

/// An entry on the journal day `day`, written at `created` on the clocks of `zone` (its `timeZone`), with `media`
/// (photos, in this order) and `places`.
func entry(
    _ day: String, created: String = "2026-12-14 21:00", zone: String = "America/Sao_Paulo",
    media: [MediaLink] = [], places: [Place] = [], conflictOf: UUID? = nil, id: UUID = UUID()
) -> Entry {
    let createdAt = moment(created, zone: zone)
    return Entry(
        id: id, day: day, timeZone: zone, createdAt: createdAt, updatedAt: createdAt, body: "",
        media: media.map { MediaRef(link: $0, type: .photo) }, places: places, conflictOf: conflictOf)
}
