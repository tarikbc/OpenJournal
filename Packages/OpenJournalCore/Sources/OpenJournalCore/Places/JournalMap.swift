import Foundation

/// What a pin on the journal map shows: a place of the entry, or a spot where some of its photos were taken.
public enum MapPinKind: Equatable, Sendable {
    case place, photo
}

/// One pin on the journal map.
public struct MapPin: Equatable, Sendable, Identifiable {
    /// "<entry id>-place-<i>" or "<entry id>-photo-<i>": the pin's position among the entry's pins of its kind.
    public let id: String
    public let entryID: UUID
    /// The entry's journal day ("yyyy-MM-dd").
    public let day: String
    public let point: GeoPoint
    /// The place name; nil for a photo pin.
    public let name: String?
    public let kind: MapPinKind
    /// The photos at a photo pin's spot (1 or more); 0 for a place pin.
    public let photoCount: Int

    public init(
        id: String, entryID: UUID, day: String, point: GeoPoint, name: String?, kind: MapPinKind, photoCount: Int
    ) {
        self.id = id
        self.entryID = entryID
        self.day = day
        self.point = point
        self.name = name
        self.kind = kind
        self.photoCount = photoCount
    }
}

/// Photos of one entry taken near each other.
public struct PhotoSpot: Equatable, Sendable {
    /// The position of the spot's first photo.
    public let point: GeoPoint
    public let photoCount: Int
}

/// Which pins each entry gets on the journal map, and which entries have no place.
///
/// The map's entries are the entries that are not conflict copies (`conflictOf == nil`) and whose `day` is a date.
/// Future days count. An entry's pins are its valid places; an entry with no valid place gets pins at its photos'
/// positions instead. Photo positions come from Immich links only (`positions` is keyed by Immich asset id); photos
/// still on the iPhone only have none. Everything here lives in memory: callers never log or store a point or a name.
public enum JournalMap {
    /// A photo within this distance (meters) of a spot's first photo belongs to that spot.
    public static let photoMergeMeters = 200.0
    /// An entry with no place gets at most this many photo pins (the spots with the most photos).
    public static let maxPhotoPins = 3

    /// The places of `entry` that have a valid point (not missing, in range, not 0,0), in entry order.
    public static func validPlaces(of entry: Entry) -> [Place] {
        validPlacePoints(of: entry).map(\.place)
    }

    /// The Immich asset ids to read positions for: those of the map's entries with no valid place, by journal day,
    /// in media order, each id once per day. Days with no such id are left out.
    public static func assetsToRead(in entries: [Entry]) -> [String: [String]] {
        var ids: [String: [String]] = [:]
        var seen: [String: Set<String>] = [:]
        for entry in entries where isOnMap(entry, year: nil) && validPlacePoints(of: entry).isEmpty {
            for ref in entry.media {
                guard case .immich(let assetId) = ref.link else { continue }
                if seen[entry.day, default: []].insert(assetId).inserted {
                    ids[entry.day, default: []].append(assetId)
                }
            }
        }
        return ids
    }

    /// The spots where the entry's photos were taken: its Immich photos with a position, in media order, grouped at
    /// `photoMergeMeters`. A spot's point is its first photo's position. With a `limit`, only the `limit` spots with
    /// the most photos stay (on a tie the earlier spot), still in media order.
    public static func photoSpots(of entry: Entry, positions: [String: GeoPoint], limit: Int?) -> [PhotoSpot] {
        let points = entry.media.compactMap { ref -> GeoPoint? in
            guard case .immich(let assetId) = ref.link else { return nil }
            return positions[assetId]
        }
        let spots = GeoPoint.clusters(points, within: photoMergeMeters).map {
            PhotoSpot(point: $0.anchor, photoCount: $0.members.count)
        }
        guard let limit, limit < spots.count else { return spots }
        let kept = spots.indices
            .sorted { a, b in
                spots[a].photoCount != spots[b].photoCount ? spots[a].photoCount > spots[b].photoCount : a < b
            }
            .prefix(max(0, limit))
        return kept.sorted().map { spots[$0] }
    }

    /// The pins of the map's entries in `year` (every year when nil), in entry order: one `.place` pin per valid
    /// place; for an entry with no valid place, a `.photo` pin per photo spot (at most `maxPhotoPins`).
    public static func pins(for entries: [Entry], positions: [String: GeoPoint], year: Int?) -> [MapPin] {
        var pins: [MapPin] = []
        for entry in entries where isOnMap(entry, year: year) {
            let prefix = entry.id.uuidString
            let places = validPlacePoints(of: entry)
            if !places.isEmpty {
                for (index, (place, point)) in places.enumerated() {
                    pins.append(
                        MapPin(
                            id: "\(prefix)-place-\(index)", entryID: entry.id, day: entry.day, point: point,
                            name: place.name, kind: .place, photoCount: 0))
                }
            } else {
                let spots = photoSpots(of: entry, positions: positions, limit: maxPhotoPins)
                for (index, spot) in spots.enumerated() {
                    pins.append(
                        MapPin(
                            id: "\(prefix)-photo-\(index)", entryID: entry.id, day: entry.day, point: spot.point,
                            name: nil, kind: .photo, photoCount: spot.photoCount))
                }
            }
        }
        return pins
    }

    /// The map's entries in `year` (every year when nil) that get no pin: no valid place and no photo with a position.
    public static func unplacedCount(in entries: [Entry], positions: [String: GeoPoint], year: Int?) -> Int {
        entries.reduce(0) { count, entry in
            guard isOnMap(entry, year: year), validPlacePoints(of: entry).isEmpty else { return count }
            // One photo with a position makes one photo spot.
            let hasSpot = entry.media.contains { ref in
                guard case .immich(let assetId) = ref.link else { return false }
                return positions[assetId] != nil
            }
            return hasSpot ? count : count + 1
        }
    }

    // MARK: Private

    /// Not a conflict copy, a day that is a date, and in `year` when one is given.
    private static func isOnMap(_ entry: Entry, year: Int?) -> Bool {
        guard entry.conflictOf == nil, let day = CalendarDay(entry.day) else { return false }
        guard let year else { return true }
        return day.year == year
    }

    private static func validPlacePoints(of entry: Entry) -> [(place: Place, point: GeoPoint)] {
        entry.places.compactMap { place in
            GeoPoint(latitude: place.latitude as Double?, longitude: place.longitude as Double?).map { (place, $0) }
        }
    }
}
