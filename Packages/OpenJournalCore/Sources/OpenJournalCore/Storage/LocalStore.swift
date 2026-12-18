import Foundation

/// Sync bookkeeping for one entry held in the local store.
public struct LocalRecord: Codable, Equatable, Sendable {
    /// Revision of the stored blob.
    public var revision: UInt64
    /// The server revision a dirty edit builds on. Equals `revision` when clean; 0 if the server never had the entry.
    public var baseRevision: UInt64
    public var dirty: Bool
    /// A server revision this device could not open. While it is above `baseRevision`, the entry is not pushed.
    public var unreadableRevision: UInt64?

    public init(revision: UInt64, baseRevision: UInt64, dirty: Bool, unreadableRevision: UInt64? = nil) {
        self.revision = revision
        self.baseRevision = baseRevision
        self.dirty = dirty
        self.unreadableRevision = unreadableRevision
    }
}

public enum LocalStoreError: Error, Equatable, Sendable {
    case unknownEntry(UUID)
    /// `state.json` has another schema than this app version reads (a later version wrote it). The store does not
    /// open, and the file is left as it is.
    case unsupportedSchema(Int)
}

/// The on-disk copy of the journal: sealed entry blobs exactly as the server stores them,
/// plus sync state. Blobs stay sealed; this type never sees keys or plaintext.
public actor LocalStore {
    private struct Stored: Codable {
        var revision: UInt64
        var baseRevision: UInt64
        var dirty: Bool
        var unreadableRevision: UInt64?
        var file: String
        /// Content hashes of the versions this device has held, oldest first (see `knownContent(_:)`).
        var known: [String]?

        var local: LocalRecord {
            LocalRecord(
                revision: revision, baseRevision: baseRevision, dirty: dirty,
                unreadableRevision: unreadableRevision)
        }
    }

    private struct State: Codable {
        var schema: Int
        var cursor: Int64
        var feedId: String?
        var records: [String: Stored]
    }

    /// Only the schema field, read before the rest: a later schema can have another shape.
    private struct Header: Decodable {
        var schema: Int?
    }

    private static let schema = 1
    /// How many content hashes a record keeps (`knownContent(_:)`).
    public static let knownContentLimit = 64

    private let stateURL: URL
    private let entriesURL: URL
    private var state: State

    /// Opens the store, creating the folder if needed. A missing `state.json` is a new empty
    /// store; an unreadable one throws, so a damaged file never silently empties the journal.
    /// A `state.json` with another schema (written by a later app version) throws
    /// `LocalStoreError.unsupportedSchema` before anything in the folder changes.
    /// Blob files no record points at (left by a crash) are deleted.
    public init(directory: URL) throws {
        let fm = FileManager.default
        entriesURL = directory.appendingPathComponent("entries", isDirectory: true)
        stateURL = directory.appendingPathComponent("state.json")
        try fm.createDirectory(at: entriesURL, withIntermediateDirectories: true)
        let loaded: State
        if fm.fileExists(atPath: stateURL.path) {
            let data = try Data(contentsOf: stateURL)
            let schema = try JournalJSON.decode(Header.self, from: data).schema ?? 0
            guard schema == Self.schema else { throw LocalStoreError.unsupportedSchema(schema) }
            loaded = try JournalJSON.decode(State.self, from: data)
        } else {
            loaded = State(schema: Self.schema, cursor: 0, feedId: nil, records: [:])
        }
        state = loaded
        let referenced = Set(loaded.records.values.map(\.file))
        for name in try fm.contentsOfDirectory(atPath: entriesURL.path)
        where name.hasSuffix(".blob") && !referenced.contains(name) {
            try? fm.removeItem(at: entriesURL.appendingPathComponent(name))
        }
    }

    /// True when `directory` holds a store's data: a `state.json` (even with no records) or a blob file. It opens
    /// nothing, so it is safe to call while the store is not open. The app reads it to never offer a new journal
    /// over entries this device holds.
    public static func holdsData(in directory: URL) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.appendingPathComponent("state.json").path) { return true }
        let entries = directory.appendingPathComponent("entries", isDirectory: true)
        let names = (try? fm.contentsOfDirectory(atPath: entries.path)) ?? []
        return names.contains { $0.hasSuffix(".blob") }
    }

    public var cursor: Int64 { state.cursor }
    public var feedId: String? { state.feedId }

    public func record(_ id: UUID) -> LocalRecord? { state.records[Self.key(id)]?.local }

    public func ids() -> [UUID] { state.records.keys.compactMap { UUID(uuidString: $0) } }

    public func dirtyIDs() -> [UUID] {
        state.records.filter { $0.value.dirty }.keys.compactMap { UUID(uuidString: $0) }
    }

    public func blob(_ id: UUID) throws -> Data? {
        guard let stored = state.records[Self.key(id)] else { return nil }
        return try Data(contentsOf: entriesURL.appendingPathComponent(stored.file))
    }

    /// Writes the blob to a new file, then the state that points at it, then deletes the old file.
    /// A crash never pairs a record with another revision's blob.
    /// `unreadableRevision` is kept while it is greater than the new `baseRevision` (the new version does not
    /// build on the server's unreadable one, so it must not be pushed over it); otherwise it is cleared.
    /// `contentHash` is `EntryPayload.contentHash(key:)` of the blob's payload, when the caller knows it (every local
    /// save, and every pulled version that opens). It is added to `knownContent(_:)` in the same state write.
    /// Pass nil for a blob that does not open, or one sealed again with the same payload.
    public func put(
        id: UUID, revision: UInt64, baseRevision: UInt64, blob: Data, dirty: Bool, contentHash: String? = nil
    ) throws {
        let key = Self.key(id)
        let file = "\(key)-\(Self.randomSuffix()).blob"
        let fileURL = entriesURL.appendingPathComponent(file)
        try blob.write(to: fileURL, options: Self.writeOptions)
        var next = state
        let old = next.records[key]?.file
        let unreadable = next.records[key]?.unreadableRevision.flatMap { $0 > baseRevision ? $0 : nil }
        var known = next.records[key]?.known ?? []
        if let contentHash {
            known.removeAll { $0 == contentHash }
            known.append(contentHash)
            known = Array(known.suffix(Self.knownContentLimit))
        }
        next.records[key] = Stored(
            revision: revision, baseRevision: baseRevision, dirty: dirty, unreadableRevision: unreadable, file: file,
            known: known.isEmpty ? nil : known)
        do {
            try commit(next)
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
        if let old { try? FileManager.default.removeItem(at: entriesURL.appendingPathComponent(old)) }
    }

    /// Content hashes (`EntryPayload.contentHash(key:)`) of the versions of this entry that this device has held:
    /// saved locally or pulled, the most recent `knownContentLimit`, oldest first. Sync uses them to tell a
    /// version this device has seen (an ancestor of its own) from an edit it has never seen.
    public func knownContent(_ id: UUID) -> [String] { state.records[Self.key(id)]?.known ?? [] }

    /// Clears `dirty` only if the record still holds the pushed revision and blob. If a newer
    /// local edit landed during the push, the record stays dirty (no error).
    public func markClean(id: UUID, revision: UInt64, pushedBlob: Data) throws {
        var stored = try existing(id)
        guard stored.revision == revision,
            (try? Data(contentsOf: entriesURL.appendingPathComponent(stored.file))) == pushedBlob
        else { return }
        stored.dirty = false
        stored.baseRevision = revision
        try update(id, stored)
    }

    /// Keeps blob and revision; marks the entry to be pushed again.
    public func markDirty(id: UUID, baseRevision: UInt64) throws {
        var stored = try existing(id)
        stored.dirty = true
        stored.baseRevision = baseRevision
        try update(id, stored)
    }

    /// The server holds a newer revision this device cannot open. The old blob and revision stay.
    public func markUnreadable(id: UUID, serverRevision: UInt64) throws {
        var stored = try existing(id)
        stored.unreadableRevision = serverRevision
        try update(id, stored)
    }

    /// Drops the `unreadableRevision` mark: the server no longer holds that revision (it was restored).
    public func clearUnreadable(id: UUID) throws {
        var stored = try existing(id)
        stored.unreadableRevision = nil
        try update(id, stored)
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

    private func existing(_ id: UUID) throws -> Stored {
        guard let stored = state.records[Self.key(id)] else { throw LocalStoreError.unknownEntry(id) }
        return stored
    }

    private func update(_ id: UUID, _ stored: Stored) throws {
        var next = state
        next.records[Self.key(id)] = stored
        try commit(next)
    }

    private func commit(_ next: State) throws {
        try JournalJSON.encode(next).write(to: stateURL, options: Self.writeOptions)
        state = next
    }

    private static func key(_ id: UUID) -> String { id.uuidString.lowercased() }

    private static func randomSuffix() -> String {
        (0..<8).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }

    private static var writeOptions: Data.WritingOptions {
        #if os(iOS)
        [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        [.atomic]
        #endif
    }
}
