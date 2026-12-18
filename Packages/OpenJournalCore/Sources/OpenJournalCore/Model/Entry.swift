import CryptoKit
import Foundation

/// Thrown when a payload carries a `schemaVersion` this reader does not know.
/// Such a payload must not be rewritten: unknown fields would be lost.
public enum EntryDecodingError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
}

public struct Entry: Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var day: String
    public var timeZone: String
    public var createdAt: Date
    public var updatedAt: Date
    public var title: String?
    public var body: String
    public var media: [MediaRef]
    public var places: [Place]
    public var attachments: [AttachmentRef]
    public var extras: [Extra]
    public var source: String?
    /// Set on the copy kept after a sync conflict: the id of the entry it conflicted with.
    public var conflictOf: UUID?
    public var schemaVersion: Int

    public init(
        id: UUID, day: String, timeZone: String, createdAt: Date, updatedAt: Date,
        title: String? = nil, body: String, media: [MediaRef] = [], places: [Place] = [],
        attachments: [AttachmentRef] = [], extras: [Extra] = [], source: String? = nil,
        conflictOf: UUID? = nil, schemaVersion: Int = 1
    ) {
        self.id = id
        self.day = day
        self.timeZone = timeZone
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.title = title
        self.body = body
        self.media = media
        self.places = places
        self.attachments = attachments
        self.extras = extras
        self.source = source
        self.conflictOf = conflictOf
        self.schemaVersion = schemaVersion
    }

    private enum CodingKeys: String, CodingKey {
        case id, day, timeZone, createdAt, updatedAt, title, body, media, places, attachments, extras, source,
            conflictOf, schemaVersion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .schemaVersion)
        guard version == 1 else { throw EntryDecodingError.unsupportedSchemaVersion(version) }
        schemaVersion = version
        id = try JournalUUID.decode(from: c.superDecoder(forKey: .id).singleValueContainer())
        day = try c.decode(String.self, forKey: .day)
        timeZone = try c.decode(String.self, forKey: .timeZone)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        body = try c.decode(String.self, forKey: .body)
        media = try c.decode([MediaRef].self, forKey: .media)
        places = try c.decode([Place].self, forKey: .places)
        attachments = try c.decode([AttachmentRef].self, forKey: .attachments)
        extras = try c.decode([Extra].self, forKey: .extras)
        source = try c.decodeIfPresent(String.self, forKey: .source)
        if c.contains(.conflictOf), try !c.decodeNil(forKey: .conflictOf) {
            conflictOf = try JournalUUID.decode(from: c.superDecoder(forKey: .conflictOf).singleValueContainer())
        } else {
            conflictOf = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try JournalUUID.encode(id, to: c.superEncoder(forKey: .id))
        try c.encode(day, forKey: .day)
        try c.encode(timeZone, forKey: .timeZone)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encode(body, forKey: .body)
        try c.encode(media, forKey: .media)
        try c.encode(places, forKey: .places)
        try c.encode(attachments, forKey: .attachments)
        try c.encode(extras, forKey: .extras)
        try c.encodeIfPresent(source, forKey: .source)
        if let conflictOf { try JournalUUID.encode(conflictOf, to: c.superEncoder(forKey: .conflictOf)) }
        try c.encode(schemaVersion, forKey: .schemaVersion)
    }
}

public enum MediaType: String, Codable, Sendable, Equatable, Hashable {
    case photo, video, livePhoto
}

public struct PendingPhoto: Codable, Sendable, Equatable, Hashable {
    public var localIdentifier: String
    public var sha1Base64: String
    public var capturedAt: Date
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(localIdentifier: String, sha1Base64: String, capturedAt: Date, pixelWidth: Int, pixelHeight: Int) {
        self.localIdentifier = localIdentifier
        self.sha1Base64 = sha1Base64
        self.capturedAt = capturedAt
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public enum MediaLink: Codable, Sendable, Equatable, Hashable {
    case immich(assetId: String)
    case pending(PendingPhoto)

    private enum CodingKeys: String, CodingKey {
        case kind, assetId, localIdentifier, sha1Base64, capturedAt, pixelWidth, pixelHeight
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "immich":
            self = .immich(assetId: try c.decode(String.self, forKey: .assetId))
        case "pending":
            self = .pending(
                PendingPhoto(
                    localIdentifier: try c.decode(String.self, forKey: .localIdentifier),
                    sha1Base64: try c.decode(String.self, forKey: .sha1Base64),
                    capturedAt: try c.decode(Date.self, forKey: .capturedAt),
                    pixelWidth: try c.decode(Int.self, forKey: .pixelWidth),
                    pixelHeight: try c.decode(Int.self, forKey: .pixelHeight)))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "Unknown media link kind: \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .immich(let assetId):
            try c.encode("immich", forKey: .kind)
            try c.encode(assetId, forKey: .assetId)
        case .pending(let p):
            try c.encode("pending", forKey: .kind)
            try c.encode(p.localIdentifier, forKey: .localIdentifier)
            try c.encode(p.sha1Base64, forKey: .sha1Base64)
            try c.encode(p.capturedAt, forKey: .capturedAt)
            try c.encode(p.pixelWidth, forKey: .pixelWidth)
            try c.encode(p.pixelHeight, forKey: .pixelHeight)
        }
    }
}

public struct MediaRef: Codable, Sendable, Equatable, Hashable {
    public var link: MediaLink
    public var type: MediaType
    public var caption: String?

    public init(link: MediaLink, type: MediaType, caption: String? = nil) {
        self.link = link
        self.type = type
        self.caption = caption
    }
}

public enum PlaceSource: String, Codable, Sendable, Equatable, Hashable {
    case current, search, photo, migration
}

public struct Place: Codable, Sendable, Equatable, Hashable {
    public var name: String
    public var address: String?
    public var latitude: Double
    public var longitude: Double
    public var source: PlaceSource

    public init(name: String, address: String? = nil, latitude: Double, longitude: Double, source: PlaceSource) {
        self.name = name
        self.address = address
        self.latitude = latitude
        self.longitude = longitude
        self.source = source
    }
}

public struct AttachmentRef: Codable, Sendable, Equatable, Hashable {
    public var id: UUID
    public var kind: String
    public var fileName: String
    public var byteCount: Int

    public init(id: UUID, kind: String, fileName: String, byteCount: Int) {
        self.id = id
        self.kind = kind
        self.fileName = fileName
        self.byteCount = byteCount
    }

    private enum CodingKeys: String, CodingKey { case id, kind, fileName, byteCount }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try JournalUUID.decode(from: c.superDecoder(forKey: .id).singleValueContainer())
        kind = try c.decode(String.self, forKey: .kind)
        fileName = try c.decode(String.self, forKey: .fileName)
        byteCount = try c.decode(Int.self, forKey: .byteCount)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try JournalUUID.encode(id, to: c.superEncoder(forKey: .id))
        try c.encode(kind, forKey: .kind)
        try c.encode(fileName, forKey: .fileName)
        try c.encode(byteCount, forKey: .byteCount)
    }
}

public struct Extra: Codable, Sendable, Equatable, Hashable {
    public var kind: String
    public var text: String

    public init(kind: String, text: String) {
        self.kind = kind
        self.text = text
    }
}

public enum EntryPayload: Codable, Sendable, Equatable, Hashable {
    case entry(Entry)
    case deleted(id: UUID, deletedAt: Date)

    private enum CodingKeys: String, CodingKey { case type, entry, id, deletedAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "entry":
            self = .entry(try c.decode(Entry.self, forKey: .entry))
        case "deleted":
            self = .deleted(
                id: try JournalUUID.decode(from: c.superDecoder(forKey: .id).singleValueContainer()),
                deletedAt: try c.decode(Date.self, forKey: .deletedAt))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .type, in: c, debugDescription: "Unknown payload type: \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .entry(let entry):
            try c.encode("entry", forKey: .type)
            try c.encode(entry, forKey: .entry)
        case .deleted(let id, let deletedAt):
            try c.encode("deleted", forKey: .type)
            try JournalUUID.encode(id, to: c.superEncoder(forKey: .id))
            try c.encode(deletedAt, forKey: .deletedAt)
        }
    }
}

extension EntryPayload {
    /// HMAC-SHA256 of the canonical JSON (`JournalJSON.encode`), base64. Its key is derived from the journal key
    /// (HKDF-SHA256, no salt, info `openjournal-content-hash`, 32 bytes), so a stored hash tells nothing about the
    /// content without the journal key, not even for a guessable payload such as a deletion. The same content
    /// under the same journal key gives the same hash at any revision and under any seal. Sync keeps the hashes
    /// of the versions a device has held (`LocalStore.knownContent`).
    public func contentHash(key: JournalKey) throws -> String {
        let hashKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key.symmetricKey, info: Data("openjournal-content-hash".utf8), outputByteCount: 32)
        let code = HMAC<SHA256>.authenticationCode(for: try JournalJSON.encode(self), using: hashKey)
        return Data(code).base64EncodedString()
    }
}
