import Foundation

public struct PairResult: Codable, Equatable, Sendable {
    /// 32 lowercase hex characters (not a UUID).
    public let deviceId: String
    public let token: String
}

public struct Change: Equatable, Sendable, Decodable {
    public let id: UUID
    public let revision: UInt64
    public let seq: Int64
    public let blob: Data

    private enum CodingKeys: String, CodingKey { case id, revision, seq, blob }

    public init(id: UUID, revision: UInt64, seq: Int64, blob: Data) {
        self.id = id
        self.revision = revision
        self.seq = seq
        self.blob = blob
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let text = try c.decode(String.self, forKey: .id)
        // The wire format is a lowercase canonical UUID.
        guard text == text.lowercased(), let id = UUID(uuidString: text) else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "Malformed change id")
        }
        self.id = id
        revision = try c.decode(UInt64.self, forKey: .revision)
        seq = try c.decode(Int64.self, forKey: .seq)
        blob = try c.decode(Data.self, forKey: .blob)
    }
}

public struct ChangesPage: Equatable, Sendable, Decodable {
    public let changes: [Change]
    public let cursor: Int64
    public let more: Bool
    /// 32 lowercase hex characters. A new value means the server was restored or reset (spec/FORMAT.md).
    public let feedId: String

    public init(changes: [Change], cursor: Int64, more: Bool, feedId: String) {
        self.changes = changes
        self.cursor = cursor
        self.more = more
        self.feedId = feedId
    }
}

/// The answer to `PUT /v1/entries/{id}`. `seq` is not a cursor: only `GET /v1/changes` moves the cursor.
public struct PutResult: Equatable, Sendable, Decodable {
    public let seq: Int64
    public let feedId: String

    public init(seq: Int64, feedId: String) {
        self.seq = seq
        self.feedId = feedId
    }
}

/// The server's size limits (spec/FORMAT.md section 3). Larger requests get `413 too_large`.
public enum OpenJournalLimits {
    /// The largest sealed entry blob.
    public static let maxEntryBlobBytes = 1 << 20
    /// The largest sealed attachment.
    public static let maxAttachmentBytes = 50 << 20
    /// The largest JSON request body.
    public static let maxJSONBodyBytes = 2 << 20
}

public enum OpenJournalAPIError: Error, Equatable, Sendable {
    case unauthorized
    case invalidInvite
    case pairingLocked
    case notFound
    case exists
    case tooLarge
    case conflict(currentRevision: UInt64)
    case badRequest
    /// The server answered with a status this client does not map (including non-JSON 404 and 405).
    case http(Int)
    /// The response was not HTTP, or the change feed did not advance.
    case invalidResponse
    /// The feed id changed between pages: the server was restored or reset during the pull. Restart the pull.
    case feedChanged
    /// The address in use (home or away) changed between pages of a pull: the network changed. Sync again.
    case addressChanged
}
