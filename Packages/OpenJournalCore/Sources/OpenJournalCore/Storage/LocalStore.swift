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
        /// The blob of the version a dirty edit builds on (at `baseRevision`), when the store held it. Never set
        /// on a clean record.
        var baseFile: String?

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

    private static let schema = 1

    private let stateURL: URL
    private let entriesURL: URL
    private var state: State

    /// Opens the store, creating the folder if needed. A missing `state.json` is a new empty
    /// store; an unreadable one throws, so a damaged file never silently empties the journal.
    /// Blob files no record points at as its blob or base blob (left by a crash) are deleted.
    public init(directory: URL) throws {
        let fm = FileManager.default
        entriesURL = directory.appendingPathComponent("entries", isDirectory: true)
        stateURL = directory.appendingPathComponent("state.json")
        try fm.createDirectory(at: entriesURL, withIntermediateDirectories: true)
        let loaded: State
        if fm.fileExists(atPath: stateURL.path) {
            loaded = try JournalJSON.decode(State.self, from: try Data(contentsOf: stateURL))
        } else {
            loaded = State(schema: Self.schema, cursor: 0, feedId: nil, records: [:])
        }
        state = loaded
        let referenced = Set(loaded.records.values.flatMap { [$0.file, $0.baseFile].compactMap { $0 } })
        for name in try fm.contentsOfDirectory(atPath: entriesURL.path)
        where name.hasSuffix(".blob") && !referenced.contains(name) {
            try? fm.removeItem(at: entriesURL.appendingPathComponent(name))
        }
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

    /// Writes the blob to a new file, then the state that points at it, then deletes the files no longer used.
    /// A crash never pairs a record with another revision's blob.
    /// A dirty version keeps the blob of the version it builds on (`baseBlob(_:)`): the replaced blob when the
    /// record was clean at `baseRevision`, or the base blob it already had when it was dirty on the same base.
    /// A clean version has none.
    /// `unreadableRevision` is kept while it is greater than the new `baseRevision` (the new version does not
    /// build on the server's unreadable one, so it must not be pushed over it); otherwise it is cleared.
    public func put(id: UUID, revision: UInt64, baseRevision: UInt64, blob: Data, dirty: Bool) throws {
        let key = Self.key(id)
        let file = "\(key)-\(Self.randomSuffix()).blob"
        let fileURL = entriesURL.appendingPathComponent(file)
        try blob.write(to: fileURL, options: Self.writeOptions)
        var next = state
        let previous = next.records[key]
        var baseFile: String?
        if dirty, let previous {
            if !previous.dirty, previous.revision == baseRevision {
                baseFile = previous.file
            } else if previous.dirty, previous.baseRevision == baseRevision {
                baseFile = previous.baseFile
            }
        }
        let unreadable = previous?.unreadableRevision.flatMap { $0 > baseRevision ? $0 : nil }
        let stored = Stored(
            revision: revision, baseRevision: baseRevision, dirty: dirty, unreadableRevision: unreadable, file: file,
            baseFile: baseFile)
        next.records[key] = stored
        do {
            try commit(next)
        } catch {
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
        deleteFiles(of: previous, keeping: stored)
    }

    /// The blob of the version a dirty record builds on, when the store holds it: the record was clean at its
    /// `baseRevision` when a local edit replaced it. Nil for a clean record, a new entry, and a record that sync
    /// marked dirty (`markDirty`).
    public func baseBlob(_ id: UUID) throws -> Data? {
        guard let name = state.records[Self.key(id)]?.baseFile else { return nil }
        return try Data(contentsOf: entriesURL.appendingPathComponent(name))
    }

    /// Clears `dirty` only if the record still holds the pushed revision and blob. If a newer
    /// local edit landed during the push, the record stays dirty (no error).
    public func markClean(id: UUID, revision: UInt64, pushedBlob: Data) throws {
        var stored = try existing(id)
        guard stored.revision == revision,
            (try? Data(contentsOf: entriesURL.appendingPathComponent(stored.file))) == pushedBlob
        else { return }
        let old = stored
        stored.dirty = false
        stored.baseRevision = revision
        stored.baseFile = nil
        try update(id, stored)
        deleteFiles(of: old, keeping: stored)
    }

    /// Keeps blob and revision; marks the entry to be pushed again. The record keeps no base blob: the store
    /// does not hold the server's version at `baseRevision`.
    public func markDirty(id: UUID, baseRevision: UInt64) throws {
        var stored = try existing(id)
        let old = stored
        stored.dirty = true
        stored.baseRevision = baseRevision
        stored.baseFile = nil
        try update(id, stored)
        deleteFiles(of: old, keeping: stored)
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

    /// Deletes the files of `old` that `new` does not point at. Call it after the state without them is saved.
    private func deleteFiles(of old: Stored?, keeping new: Stored) {
        guard let old else { return }
        let kept = Set([new.file, new.baseFile].compactMap { $0 })
        for name in [old.file, old.baseFile].compactMap({ $0 }) where !kept.contains(name) {
            try? FileManager.default.removeItem(at: entriesURL.appendingPathComponent(name))
        }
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
