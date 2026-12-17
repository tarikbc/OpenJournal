import Foundation

/// Sync bookkeeping for one entry held in the local store.
public struct LocalRecord: Codable, Equatable, Sendable {
    public var revision: UInt64
    public var dirty: Bool
    public var unreadableRevision: UInt64?

    public init(revision: UInt64, dirty: Bool, unreadableRevision: UInt64? = nil) {
        self.revision = revision
        self.dirty = dirty
        self.unreadableRevision = unreadableRevision
    }
}

/// The on-disk copy of the journal: sealed entry blobs exactly as the server stores them,
/// plus sync state. Blobs stay sealed; this type never sees keys or plaintext.
public actor LocalStore {
    private struct State: Codable {
        var schema: Int
        var cursor: Int64
        var feedId: String?
        var records: [String: LocalRecord]
    }

    private static let schema = 1

    private let stateURL: URL
    private let entriesURL: URL
    private var state: State

    /// Opens the store, creating the folder if needed. A missing `state.json` is a new empty
    /// store; an unreadable one throws, so a damaged file never silently empties the journal.
    public init(directory: URL) throws {
        let fm = FileManager.default
        entriesURL = directory.appendingPathComponent("entries", isDirectory: true)
        stateURL = directory.appendingPathComponent("state.json")
        try fm.createDirectory(at: entriesURL, withIntermediateDirectories: true)
        if fm.fileExists(atPath: stateURL.path) {
            state = try JournalJSON.decode(State.self, from: try Data(contentsOf: stateURL))
        } else {
            state = State(schema: Self.schema, cursor: 0, feedId: nil, records: [:])
        }
    }

    public var cursor: Int64 { state.cursor }
    public var feedId: String? { state.feedId }

    public func record(_ id: UUID) -> LocalRecord? { state.records[Self.key(id)] }

    public func ids() -> [UUID] { state.records.keys.compactMap { UUID(uuidString: $0) } }

    public func dirtyIDs() -> [UUID] {
        state.records.filter { $0.value.dirty }.keys.compactMap { UUID(uuidString: $0) }
    }

    public func blob(_ id: UUID) throws -> Data? {
        guard state.records[Self.key(id)] != nil else { return nil }
        return try Data(contentsOf: blobURL(id))
    }

    /// Writes the blob first, then the state, so a crash never leaves a record without its blob.
    public func put(id: UUID, revision: UInt64, blob: Data, dirty: Bool) throws {
        try blob.write(to: blobURL(id), options: Self.writeOptions)
        var next = state
        next.records[Self.key(id)] = LocalRecord(revision: revision, dirty: dirty, unreadableRevision: nil)
        try commit(next)
    }

    public func markClean(id: UUID, revision: UInt64) throws {
        guard var record = state.records[Self.key(id)] else { return }
        record.dirty = false
        record.revision = revision
        var next = state
        next.records[Self.key(id)] = record
        try commit(next)
    }

    /// The server holds a newer revision this device cannot open. The old blob and revision stay.
    public func markUnreadable(id: UUID, serverRevision: UInt64) throws {
        guard var record = state.records[Self.key(id)] else { return }
        record.unreadableRevision = serverRevision
        var next = state
        next.records[Self.key(id)] = record
        try commit(next)
    }

    public func setSync(cursor: Int64, feedId: String) throws {
        var next = state
        next.cursor = cursor
        next.feedId = feedId
        try commit(next)
    }

    public func resetCursor() throws {
        var next = state
        next.cursor = 0
        try commit(next)
    }

    private func commit(_ next: State) throws {
        try JournalJSON.encode(next).write(to: stateURL, options: Self.writeOptions)
        state = next
    }

    private func blobURL(_ id: UUID) -> URL {
        entriesURL.appendingPathComponent("\(Self.key(id)).blob")
    }

    private static func key(_ id: UUID) -> String { id.uuidString.lowercased() }

    private static var writeOptions: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        [.atomic]
        #endif
    }
}
