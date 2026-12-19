import Foundation
import OpenJournalCore

/// Finds the places where a journal day's photos were taken.
protocol DayPlaceFinding: Sendable {
    func places(onDay day: String) async -> [PhotoPlace]
}

/// The places of a journal day (05:00 to 05:00) from the iPhone's geotagged photos and Immich's photos. Points and
/// names stay in memory; names come from `PlaceNames` (Apple's reverse geocoding, one lookup at a time).
struct PhotoDayPlaces: DayPlaceFinding {
    let library: LibraryPhotos?
    let immich: (any PhotoPositionReading)?
    let placeNames: PlaceNames
    let timeZone: TimeZone

    init(
        library: LibraryPhotos?, immich: (any PhotoPositionReading)?, placeNames: PlaceNames,
        timeZone: TimeZone = .current
    ) {
        self.library = library
        self.immich = immich
        self.placeNames = placeNames
        self.timeZone = timeZone
    }

    func places(onDay day: String) async -> [PhotoPlace] {
        var points: [(point: GeoPoint, time: Date)] = []
        if let library {
            let assets = await library.assets(onDay: day, timeZone: timeZone, startHour: EntryDay.dayEndsAtHour)
            points += assets.compactMap { asset in asset.location.map { ($0, asset.capturedAt) } }
        }
        points += await immichPoints(day: day)
        points.sort { $0.time < $1.time }

        let spots = PhotoPlaces.toLookUp(PhotoPlaces.spots(points))
        var named: [(spot: PhotoPlaces.Spot, name: PlaceName)] = []
        for spot in spots {
            // Stop between lookups when the card goes away.
            if Task.isCancelled { break }
            if case .named(let name) = await placeNames.lookUp(spot.point) { named.append((spot, name)) }
        }
        return PhotoPlaces.places(named)
    }

    /// Immich's geotagged photos from [day 05:00, next day 05:00) on this iPhone's clock. The day's own window and
    /// the next calendar day's window are read (the photos after midnight are in the second). An Immich error leaves
    /// no points.
    private func immichPoints(day: String) async -> [(point: GeoPoint, time: Date)] {
        guard let immich, let first = try? DayWindow(day: day),
            let next = CalendarDay(day)?.adding(days: 1).text, let second = try? DayWindow(day: next),
            let range = DayWindows.journalDay(day, timeZone: timeZone)
        else { return [] }
        do {
            let assets = try await immich.assets(on: first) + immich.assets(on: second)
            return assets.compactMap { asset in
                guard let point = GeoPoint(latitude: asset.latitude, longitude: asset.longitude),
                    let time = TodayPhotosModel.wallTime(asset.localDateTime, timeZone: timeZone),
                    time >= range.start, time < range.end
                else { return nil }
                return (point, time)
            }
        } catch {
            return []
        }
    }
}
