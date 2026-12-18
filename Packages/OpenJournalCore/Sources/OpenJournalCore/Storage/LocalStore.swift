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

/// One change for `LocalStore.apply(_:)`. Each case does what the `LocalStore` method of the same name does.
public enum StoreChange: Equatable, Sendable {
    case put(id: UUID, revision: UInt64, baseRevision: UInt64, blob: Data, dirty: Bool, contentHash: String? = nil)
    case markClean(id: UUID, revision: UInt64, pushedBlob: Data)
    case markDirty(id: UUID, baseRevision: UInt64)
    case markUnreadable(id: UUID, serverRevision: UInt64)
    case clearUnreadable(id: UUID)
    case setSync(cursor: Int64, feedId: String)
    case resetCursor
}

/// The on-disk copy of the journal: sealed entry blobs exactly as the server stores them,
/// plus sync state. Blobs stay sealed; this type never sees keys or plaintext.
///
/// Every change is committed with one write of `state.json`. A batch (`apply(_:)`) commits many changes with one
/// write: its new blob files are written first, then the state that points at them, then the files it replaced are
/// deleted. A crash at any point leaves the previous state or the new one, each with its own blobs.
public actor LocalStore {
    private struct Stored: Codable, Equatable {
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

    /// A batch in progress: the state it builds, and the blob files it wrote and replaced.
    private struct Batch {
        var state: State
        /// New files. They are deleted if the batch is not committed.
        var written: [String] = []
        /// Files the batch's state no longer points at. They are deleted after the commit.
        var replaced: [String] = []
        var changed = false
    }

    private static let schema = 1
    /// How many content hashes a record keeps (`knownContent(_:)`).
    public static let knownContentLimit = 64

    private let stateURL: URL
    private let entriesURL: URL
    /// The committed state, as in `state.json`.
    private var state: State
    /// The open batch, while `batch(_:)` runs. Reads see it, so a change in a batch builds on the earlier ones.
    private var pending: Batch?
    /// Counts the commits since the store opened; each one wrote `state.json` once. It only grows, so it orders what
    /// callers read (`JournalRepository` drops a load older than what it shows).
    private(set) var generation: UInt64 = 0
    /// `blob(_:)` calls since the store opened (for tests).
    private(set) var blobReadCount = 0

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

    /// The state reads see: the open batch's, else the committed one.
    private var current: State { pending?.state ?? state }

    public var cursor: Int64 { current.cursor }
    public var feedId: String? { current.feedId }

    public func record(_ id: UUID) -> LocalRecord? { current.records[Self.key(id)]?.local }

    public func ids() -> [UUID] { current.records.keys.compactMap { UUID(uuidString: $0) } }

    public func dirtyIDs() -> [UUID] {
        current.records.filter { $0.value.dirty }.keys.compactMap { UUID(uuidString: $0) }
    }

    public func blob(_ id: UUID) throws -> Data? {
        blobReadCount += 1
        guard let stored = current.records[Self.key(id)] else { return nil }
        return try Data(contentsOf: entriesURL.appendingPathComponent(stored.file))
    }

    /// Content hashes (`EntryPayload.contentHash(key:)`) of the versions of this entry that this device has held:
    /// saved locally or pulled, the most recent `knownContentLimit`, oldest first. Sync uses them to tell a
    /// version this device has seen (an ancestor of its own) from an edit it has never seen.
    public func knownContent(_ id: UUID) -> [String] { current.records[Self.key(id)]?.known ?? [] }

    // MARK: Changes

    /// Applies `changes` in order, as the methods of the same names would, and commits them with one write of
    /// `state.json`. Each change sees the ones before it. If one of them throws, or the state write fails, nothing
    /// is stored: the previous state and its blobs stay as they were, and the new blob files are deleted.
    public func apply(_ changes: [StoreChange]) throws {
        try batch {
            for change in changes {
                switch change {
                case .put(let id, let revision, let baseRevision, let blob, let dirty, let contentHash):
                    try put(
                        id: id, revision: revision, baseRevision: baseRevision, blob: blob, dirty: dirty,
                        contentHash: contentHash)
                case .markClean(let id, let revision, let pushedBlob):
                    try markClean(id: id, revision: revision, pushedBlob: pushedBlob)
                case .markDirty(let id, let baseRevision):
                    try markDirty(id: id, baseRevision: baseRevision)
                case .markUnreadable(let id, let serverRevision):
                    try markUnreadable(id: id, serverRevision: serverRevision)
                case .clearUnreadable(let id):
                    try clearUnreadable(id: id)
                case .setSync(let cursor, let feedId):
                    try setSync(cursor: cursor, feedId: feedId)
                case .resetCursor:
                    try resetCursor()
                }
            }
        }
    }

    /// Runs `body` as one batch: every change it makes (through the methods of this store) is committed with one
    /// write of `state.json` when it returns, and reads in `body` see the changes before them. Blob files are written
    /// as `body` runs, before the state that points at them; the files the new state replaced are deleted after the
    /// commit. If `body` or the state write throws, nothing of the batch is stored and its new files are deleted.
    /// `body` runs on this store's executor without suspending, so no other call can run in between.
    /// A batch opened inside another joins it.
    func batch<T>(_ body: () throws -> T) throws -> T {
        if pending != nil { return try body() }
        pending = Batch(state: state)
        defer { pending = nil }
        let result: T
        let done: Batch
        do {
            result = try body()
            done = pending ?? Batch(state: state)
            if done.changed { try commit(done.state) }
        } catch {
            for file in pending?.written ?? [] { removeFile(file) }
            throw error
        }
        for file in done.replaced { removeFile(file) }
        return result
    }

    /// Runs `change` on the open batch, or as a batch of its own. `change` must not call this store; if it throws,
    /// it must throw before it writes a file or changes the batch, so the batch stays as it was.
    private func stage(_ change: (inout Batch) throws -> Void) throws {
        guard var open = pending else {
            try batch { try stage(change) }
            return
        }
        // While `change` runs, `open` is the only reference to the batch, so it changes the records in place.
        pending = nil
        defer { pending = open }
        try change(&open)
        open.changed = true
    }

    /// Writes the blob to a new file, then the state that points at it, then deletes the old file (in a batch: the
    /// state with the batch's commit, the old file after it). A crash never pairs a record with another revision's
    /// blob.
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
        try stage { batch in
            try blob.write(to: entriesURL.appendingPathComponent(file), options: Self.writeOptions)
            batch.written.append(file)
            let previous = batch.state.records[key]
            if let old = previous?.file { batch.replaced.append(old) }
            let unreadable = previous?.unreadableRevision.flatMap { $0 > baseRevision ? $0 : nil }
            var known = previous?.known ?? []
            if let contentHash {
                known.removeAll { $0 == contentHash }
                known.append(contentHash)
                known = Array(known.suffix(Self.knownContentLimit))
            }
            batch.state.records[key] = Stored(
                revision: revision, baseRevision: baseRevision, dirty: dirty, unreadableRevision: unreadable,
                file: file, known: known.isEmpty ? nil : known)
        }
    }

    /// Clears `dirty` only if the record still holds the pushed revision and blob. If a newer
    /// local edit landed during the push, the record stays dirty (no error).
    public func markClean(id: UUID, revision: UInt64, pushedBlob: Data) throws {
        try update(id) { stored in
            guard stored.revision == revision,
                (try? Data(contentsOf: entriesURL.appendingPathComponent(stored.file))) == pushedBlob
            else { return }
            stored.dirty = false
            stored.baseRevision = revision
        }
    }

    /// Keeps blob and revision; marks the entry to be pushed again.
    public func markDirty(id: UUID, baseRevision: UInt64) throws {
        try update(id) { stored in
            stored.dirty = true
            stored.baseRevision = baseRevision
        }
    }

    /// The server holds a newer revision this device cannot open. The old blob and revision stay.
    public func markUnreadable(id: UUID, serverRevision: UInt64) throws {
        try update(id) { $0.unreadableRevision = serverRevision }
    }

    /// Drops the `unreadableRevision` mark: the server no longer holds that revision (it was restored).
    public func clearUnreadable(id: UUID) throws {
        try update(id) { $0.unreadableRevision = nil }
    }

    public func setSync(cursor: Int64, feedId: String) throws {
        try stage { batch in
            batch.state.cursor = cursor
            batch.state.feedId = feedId
        }
    }

    public func resetCursor() throws {
        try stage { $0.state.cursor = 0 }
    }

    /// Changes the record of `id`; throws `unknownEntry` when there is none. A change that changes nothing (for
    /// example `markClean` after a newer local edit) is not stored.
    private func update(_ id: UUID, _ change: (inout Stored) -> Void) throws {
        let key = Self.key(id)
        guard let before = current.records[key] else { throw LocalStoreError.unknownEntry(id) }
        var stored = before
        change(&stored)
        guard stored != before else { return }
        try stage { $0.state.records[key] = stored }
    }

    private func commit(_ next: State) throws {
        try JournalJSON.encode(next).write(to: stateURL, options: Self.writeOptions)
        state = next
        generation += 1
    }

    private func removeFile(_ name: String) {
        try? FileManager.default.removeItem(at: entriesURL.appendingPathComponent(name))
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
