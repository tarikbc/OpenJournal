import CoreLocation
import Foundation
import MapKit
import OpenJournalCore
import Synchronization

/// A point on Earth where a photo was taken. Coordinates stay in memory, and go into an entry only inside the sealed
/// entry (as a `Place` the user adds). Nothing logs them.
struct GeoPoint: Sendable, Hashable {
    var latitude: Double
    var longitude: Double

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Nil for a missing or invalid point, and for 0,0 (a broken GPS tag, not a place in the sea).
    init?(latitude: Double?, longitude: Double?) {
        guard let latitude, let longitude, latitude.isFinite, longitude.isFinite, abs(latitude) <= 90,
            abs(longitude) <= 180, latitude != 0 || longitude != 0
        else { return nil }
        self.init(latitude: latitude, longitude: longitude)
    }

    init?(_ location: CLLocation?) {
        guard let location, location.horizontalAccuracy >= 0 else { return nil }
        self.init(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude)
    }

    /// The distance in meters along the Earth's surface (haversine).
    func distance(to other: GeoPoint) -> Double {
        let radians = Double.pi / 180
        let dLat = (other.latitude - latitude) * radians
        let dLon = (other.longitude - longitude) * radians
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(latitude * radians) * cos(other.latitude * radians) * sin(dLon / 2) * sin(dLon / 2)
        return 6_371_000 * 2 * atan2(sqrt(a), sqrt(1 - a))
    }
}

/// The name of a place, from reverse geocoding.
struct PlaceName: Sendable, Hashable {
    var name: String
    var address: String?
}

/// Turns a point into a place name. `MapKitPlaceNaming` is the real one; tests use fakes.
protocol PlaceNaming: Sendable {
    /// The name of the place at `point`, or nil when it has none. Throws when it cannot answer now (offline, limit).
    func placeName(for point: GeoPoint) async throws -> PlaceName?
}

/// Apple's reverse geocoding on the iPhone (`MKReverseGeocodingRequest`, the iOS 26 replacement of `CLGeocoder`).
/// The point goes to Apple's maps service only; never to the OpenJournal server or Immich.
struct MapKitPlaceNaming: PlaceNaming {
    func placeName(for point: GeoPoint) async throws -> PlaceName? {
        try await Self.lookUp(point)
    }

    @MainActor private static func lookUp(_ point: GeoPoint) async throws -> PlaceName? {
        let location = CLLocation(latitude: point.latitude, longitude: point.longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        guard let item = try await request.mapItems.first else { return nil }
        let city = item.addressRepresentations?.cityWithContext
        let name = [item.name, item.addressRepresentations?.cityName, city]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let name else { return nil }
        let address = [item.address?.shortAddress, city]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0 != name }
        return PlaceName(name: name, address: address)
    }
}

/// What a place-name lookup gave.
enum PlaceLookup: Sendable, Equatable {
    case named(PlaceName)
    /// The service answered: no name for this point.
    case unnamed
    /// No answer now (offline, cancelled, or the service's limit). Not kept, so a later lookup asks again.
    case failed
}

/// Place names for points: one lookup at a time (Apple limits reverse geocoding), with a small memory cache. Points
/// within about 100 m share a cache entry. The cache lives in memory only and is emptied on lock (`clear()`).
final class PlaceNames: Sendable {
    static let defaultCapacity = 200

    private struct Key: Hashable {
        let latitude: Int
        let longitude: Int

        /// About 110 m north to south.
        init(_ point: GeoPoint) {
            latitude = Int((point.latitude * 1000).rounded())
            longitude = Int((point.longitude * 1000).rounded())
        }
    }

    private struct State {
        var cache: [Key: PlaceLookup] = [:]
        var order: [Key] = []
        var generation = 0
        var lookups = 0
    }

    private let naming: any PlaceNaming
    private let capacity: Int
    private let state = Mutex(State())
    private let gate = SerialGate()

    init(naming: any PlaceNaming, capacity: Int = PlaceNames.defaultCapacity) {
        self.naming = naming
        self.capacity = capacity
    }

    /// How many points were sent to `naming` (for tests).
    var lookupCount: Int { state.withLock { $0.lookups } }

    /// The cached answer, with no wait.
    func cached(_ point: GeoPoint) -> PlaceLookup? {
        state.withLock { $0.cache[Key(point)] }
    }

    /// The name of the place at `point`: from the cache, else from `naming` after the lookups before it finish.
    func lookUp(_ point: GeoPoint) async -> PlaceLookup {
        let key = Key(point)
        if let hit = state.withLock({ $0.cache[key] }) { return hit }
        await gate.acquire()
        defer { gate.release() }
        // Filled by the lookup this one waited for.
        if let hit = state.withLock({ $0.cache[key] }) { return hit }
        guard !Task.isCancelled else { return .failed }
        let generation = state.withLock { state in
            state.lookups += 1
            return state.generation
        }
        let result: PlaceLookup
        do {
            result = try await naming.placeName(for: point).map(PlaceLookup.named) ?? .unnamed
        } catch {
            return .failed
        }
        state.withLock { state in
            // A lookup that started before `clear()` keeps nothing.
            guard state.generation == generation else { return }
            if state.cache.updateValue(result, forKey: key) == nil { state.order.append(key) }
            while state.order.count > capacity {
                state.cache[state.order.removeFirst()] = nil
            }
        }
        return result
    }

    /// Drops every cached point (on lock).
    func clear() {
        state.withLock { state in
            state.cache = [:]
            state.order = []
            state.generation += 1
        }
    }
}

/// Lets one caller at a time through, in the order they came.
final class SerialGate: Sendable {
    private struct State {
        var busy = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let free = state.withLock { state in
                if state.busy {
                    state.waiters.append(continuation)
                    return false
                }
                state.busy = true
                return true
            }
            if free { continuation.resume() }
        }
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.waiters.isEmpty else {
                state.busy = false
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}

/// A place where some of the day's photos were taken ("Places from these photos").
struct PhotoPlace: Sendable, Equatable, Identifiable {
    /// The place to save: its name, address, the point of the first photo there, and `.photo`.
    var place: Place
    /// The first and the last photo there (wall time).
    var first: Date
    var last: Date
    var count: Int

    /// Places are one per name.
    var id: String { PhotoPlaces.nameKey(place.name) }
}

/// Groups the day's photo points into places.
enum PhotoPlaces {
    /// A photo within this distance (meters) of a spot's first photo belongs to that spot.
    static let radius: Double = 200
    /// At most this many spots are looked up per day (the ones with the most photos).
    static let maxLookups = 8

    /// Photos taken near each other.
    struct Spot: Sendable, Equatable {
        var point: GeoPoint
        var first: Date
        var last: Date
        var count: Int
    }

    /// Groups points (in time order) into spots: a photo joins the first spot within `radius` of that spot's point.
    static func spots(_ photos: [(point: GeoPoint, time: Date)]) -> [Spot] {
        var spots: [Spot] = []
        for photo in photos {
            if let index = spots.firstIndex(where: { $0.point.distance(to: photo.point) <= radius }) {
                spots[index].first = min(spots[index].first, photo.time)
                spots[index].last = max(spots[index].last, photo.time)
                spots[index].count += 1
            } else {
                spots.append(Spot(point: photo.point, first: photo.time, last: photo.time, count: 1))
            }
        }
        return spots
    }

    /// The spots to look up: at most `maxLookups`, those with the most photos, in time order.
    static func toLookUp(_ spots: [Spot]) -> [Spot] {
        let kept = spots.enumerated()
            .sorted { a, b in
                a.element.count != b.element.count ? a.element.count > b.element.count : a.offset < b.offset
            }
            .prefix(maxLookups)
            .map(\.offset)
        return kept.sorted().map { spots[$0] }
    }

    /// One place per name (case and accents ignored): the counts add up, the times cover every spot, and the point
    /// is the earliest spot's. In time order.
    static func places(_ named: [(spot: Spot, name: PlaceName)]) -> [PhotoPlace] {
        var places: [PhotoPlace] = []
        for (spot, name) in named.sorted(by: { $0.spot.first < $1.spot.first }) {
            let key = nameKey(name.name)
            if let index = places.firstIndex(where: { $0.id == key }) {
                places[index].first = min(places[index].first, spot.first)
                places[index].last = max(places[index].last, spot.last)
                places[index].count += spot.count
            } else {
                let place = Place(
                    name: name.name, address: name.address, latitude: spot.point.latitude,
                    longitude: spot.point.longitude, source: .photo)
                places.append(PhotoPlace(place: place, first: spot.first, last: spot.last, count: spot.count))
            }
        }
        return places
    }

    /// The form of a name used to find the same place twice: no case, no accents, no outer spaces.
    static func nameKey(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
