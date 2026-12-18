import Foundation

public enum ImmichAssetType: String, Codable, Sendable, Hashable {
    case image = "IMAGE"
    case video = "VIDEO"
}

public struct ImmichAsset: Codable, Sendable, Hashable {
    public let id: String
    public let type: ImmichAssetType
    /// Local wall time with a literal `Z`, for example `2026-12-16T10:54:22.000Z`.
    public let localDateTime: String
    public let fileCreatedAt: Date
    /// Base64 SHA-1.
    public let checksum: String
    public let width: Int?
    public let height: Int?
    /// Video length in milliseconds, as Immich returns it (nil or 0 for images).
    public let duration: Int?
    public let livePhotoVideoId: String?
    public let isTrashed: Bool
    public let latitude: Double?
    public let longitude: Double?
    public let city: String?
    public let country: String?
    public let timeZone: String?

    private enum Keys: String, CodingKey {
        case id, type, localDateTime, fileCreatedAt, checksum, width, height, duration
        case livePhotoVideoId, isTrashed, exifInfo
    }
    private enum ExifKeys: String, CodingKey { case latitude, longitude, city, country, timeZone }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        type = try c.decode(ImmichAssetType.self, forKey: .type)
        localDateTime = try c.decode(String.self, forKey: .localDateTime)
        let created = try c.decode(String.self, forKey: .fileCreatedAt)
        guard let date = ImmichDates.parse(created) else {
            throw DecodingError.dataCorruptedError(
                forKey: .fileCreatedAt, in: c, debugDescription: "Not an ISO 8601 date: \(created)")
        }
        fileCreatedAt = date
        checksum = try c.decode(String.self, forKey: .checksum)
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        height = try c.decodeIfPresent(Int.self, forKey: .height)
        duration = try c.decodeIfPresent(Int.self, forKey: .duration)
        livePhotoVideoId = try c.decodeIfPresent(String.self, forKey: .livePhotoVideoId)
        isTrashed = try c.decodeIfPresent(Bool.self, forKey: .isTrashed) ?? false
        if let e = try? c.nestedContainer(keyedBy: ExifKeys.self, forKey: .exifInfo) {
            latitude = try e.decodeIfPresent(Double.self, forKey: .latitude)
            longitude = try e.decodeIfPresent(Double.self, forKey: .longitude)
            city = try e.decodeIfPresent(String.self, forKey: .city)
            country = try e.decodeIfPresent(String.self, forKey: .country)
            timeZone = try e.decodeIfPresent(String.self, forKey: .timeZone)
        } else {
            latitude = nil; longitude = nil; city = nil; country = nil; timeZone = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(type, forKey: .type)
        try c.encode(localDateTime, forKey: .localDateTime)
        try c.encode(ImmichDates.format(fileCreatedAt), forKey: .fileCreatedAt)
        try c.encode(checksum, forKey: .checksum)
        try c.encodeIfPresent(width, forKey: .width)
        try c.encodeIfPresent(height, forKey: .height)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encodeIfPresent(livePhotoVideoId, forKey: .livePhotoVideoId)
        try c.encode(isTrashed, forKey: .isTrashed)
        var e = c.nestedContainer(keyedBy: ExifKeys.self, forKey: .exifInfo)
        try e.encodeIfPresent(latitude, forKey: .latitude)
        try e.encodeIfPresent(longitude, forKey: .longitude)
        try e.encodeIfPresent(city, forKey: .city)
        try e.encodeIfPresent(country, forKey: .country)
        try e.encodeIfPresent(timeZone, forKey: .timeZone)
    }
}

/// ISO 8601 in UTC, with or without fractional seconds.
enum ImmichDates {
    static func parse(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    static func format(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }
}
