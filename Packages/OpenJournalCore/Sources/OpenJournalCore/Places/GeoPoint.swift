import Foundation

/// A point on Earth: the position of a place or of a photo. Coordinates stay in memory, and go into an entry only
/// inside the sealed entry (as a `Place`). Nothing logs them. Not `Codable` on purpose.
public struct GeoPoint: Sendable, Hashable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Nil for a missing or invalid point, and for 0,0 (a broken GPS tag, not a place in the sea).
    public init?(latitude: Double?, longitude: Double?) {
        guard let latitude, let longitude, latitude.isFinite, longitude.isFinite, abs(latitude) <= 90,
            abs(longitude) <= 180, latitude != 0 || longitude != 0
        else { return nil }
        self.init(latitude: latitude, longitude: longitude)
    }

    /// The distance in meters along the Earth's surface (haversine).
    public func distance(to other: GeoPoint) -> Double {
        let radians = Double.pi / 180
        let dLat = (other.latitude - latitude) * radians
        let dLon = (other.longitude - longitude) * radians
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(latitude * radians) * cos(other.latitude * radians) * sin(dLon / 2) * sin(dLon / 2)
        return 6_371_000 * 2 * atan2(sqrt(a), sqrt(1 - a))
    }

    /// About the meters in one degree of latitude (6,371,000 m × π / 180 = 111,194.93 m). Two points are at least
    /// `|Δlatitude| × metersPerDegree` apart (to the mm), so `clusters` skips the haversine for a point farther north
    /// or south than that.
    static let metersPerDegree = 111_195.0

    /// Groups points: each point, in input order, joins the first cluster whose anchor is at most `meters` away;
    /// else it starts a new cluster with itself as the anchor. Anchors never move.
    public static func clusters(_ points: [GeoPoint], within meters: Double) -> [GeoCluster] {
        var anchors: [GeoPoint] = []
        var members: [[Int]] = []
        for (index, point) in points.enumerated() {
            let found = anchors.firstIndex { anchor in
                // A far latitude rules the anchor out with no trigonometry.
                abs(anchor.latitude - point.latitude) * metersPerDegree <= meters
                    && anchor.distance(to: point) <= meters
            }
            if let found {
                members[found].append(index)
            } else {
                anchors.append(point)
                members.append([index])
            }
        }
        return zip(anchors, members).map { GeoCluster(anchor: $0, members: $1) }
    }
}

/// Points that `GeoPoint.clusters(_:within:)` put together.
public struct GeoCluster: Equatable, Sendable {
    /// The first point of the cluster.
    public let anchor: GeoPoint
    /// Indexes into the input of `clusters(_:within:)`, in input order.
    public let members: [Int]
}
