import Foundation
import Observation

public enum JournalRepositoryError: Error, Equatable, Sendable {
    /// `save(_:original:)` got `original == nil` for an id that already has a stored record.
    case entryAlreadyExists(UUID)
    /// `save(_:original:)` got an `original` with another id than the entry.
    case originalMismatch
    /// `delete(_:)` was refused: the stored entry is no longer the one shown (or the server holds a version this
    /// app cannot read). Nothing was changed.
    case changedSinceShown
    /// The repository was closed (the app locked). It holds no key and does nothing.
    case closed
}

/// The decrypted journal the screens use: lists entries, saves and deletes them as local edits, and runs sync.
///
/// No edit is ever silently lost or overwritten. Every save and delete reads the record, decides and writes
/// it in one step on the store's executor (the helpers take an `isolated LocalStore`, like `SyncEngine`), so
/// a sync cannot change the record in between. An edit that no longer builds on what is stored is kept as a new
/// entry with `conflictOf` set. The repository holds the key only while it exists.
/// Nothing here logs entry contents or keys.
@MainActor @Observable
public final class JournalRepository {
    /// Every stored entry that opens and is not deleted: `day` descending, then `createdAt` descending.
    public private(set) var entries: [Entry] = []
    /// Stored entries that do not open (another key version or a newer schema). They stay in the store.
    public private(set) var unreadableCount = 0
    public private(set) var lastSync: SyncReport?
    /// Ids of stored entries with a local edit the server does not have yet (read in `load()`).
    public private(set) var unsyncedIDs: Set<UUID> = []

    @ObservationIgnored private let store: LocalStore
    @ObservationIgnored private let engine: SyncEngine
    @ObservationIgnored private var key: JournalKey?
    @ObservationIgnored private let now: @Sendable () -> Date

    public init(
        store: LocalStore, engine: SyncEngine, key: JournalKey, now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.store = store
        self.engine = engine
        self.key = key
        self.now = now
    }

    /// True after `close()`.
    public var isClosed: Bool { key == nil }

    /// Drops the key and every decrypted entry. Afterwards `load()` does nothing, `sync()` returns
    /// `JournalRepositoryError.closed`, and `save`/`delete` throw it. A call already running stops at its next
    /// step (it never stores decrypted entries in a closed repository).
    public func close() {
        key = nil
        entries = []
        unreadableCount = 0
        unsyncedIDs = []
        lastSync = nil
    }

    /// Reads every stored blob. Blobs that do not open are counted, not thrown. Does nothing when closed.
    public func load() async throws {
        guard let key else { return }
        let loaded = try await Self.readAll(key: key, store: store)
        let dirty = Set(await store.dirtyIDs())
        guard self.key != nil else { return }
        entries = loaded.entries
        unreadableCount = loaded.unreadable
        unsyncedIDs = dirty
    }

    /// Saves `entry` as a local edit and returns what was stored (`updatedAt` set to now).
    /// `original` is the entry value the editor opened (`nil` for a new entry); an editor that saves again
    /// passes the returned entry as its next `original`. If the stored entry no longer equals `original`
    /// (a sync changed it, it was deleted, it does not open) or the server holds a version this app cannot read,
    /// the edit is stored as a new entry with `conflictOf` = the original id, and that copy is returned.
    @discardableResult
    public func save(_ entry: Entry, original: Entry?) async throws -> Entry {
        guard let key else { throw JournalRepositoryError.closed }
        let saved = try await Self.commitSave(entry, original: original, now: now(), key: key, store: store)
        try await load()
        return saved
    }

    /// Stores a `.deleted` payload for `shown.id` as a local edit. Throws `JournalRepositoryError.changedSinceShown`
    /// and changes nothing when the stored payload is no longer exactly `.entry(shown)` (another device's edit was
    /// pulled, it does not open, it was deleted) or the record has an `unreadableRevision`.
    public func delete(_ shown: Entry) async throws {
        guard let key else { throw JournalRepositoryError.closed }
        try await Self.commitDelete(shown, now: now(), key: key, store: store)
        try await load()
    }

    /// Runs the sync engine, then always reloads (after an error too: the engine keeps what it applied before it). Returns the error instead of throwing, so the UI can show "offline";
    /// nothing is lost then.
    public func sync() async -> Error? {
        guard let key else { return JournalRepositoryError.closed }
        var failure: Error?
        do {
            let report = try await engine.sync(key: key)
            if !isClosed { lastSync = report }
        } catch {
            failure = error
        }
        do {
            try await load()
        } catch {
            failure = failure ?? error
        }
        return failure
    }

    // MARK: Store steps (one isolated step each)

    private static func readAll(
        key: JournalKey, store: isolated LocalStore
    ) throws -> (entries: [Entry], unreadable: Int) {
        var result: [Entry] = []
        var unreadable = 0
        for id in store.ids() {
            guard let record = store.record(id), let blob = try store.blob(id) else { continue }
            guard let payload = try? EntryCipher.open(blob, id: id, revision: record.revision, key: key) else {
                unreadable += 1
                continue
            }
            if case .entry(let entry) = payload { result.append(entry) }
        }
        result.sort {
            if $0.day != $1.day { return $0.day > $1.day }
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
        return (result, unreadable)
    }

    private static func commitSave(
        _ entry: Entry, original: Entry?, now: Date, key: JournalKey, store: isolated LocalStore
    ) throws -> Entry {
        var edited = entry
        edited.updatedAt = now
        let record = store.record(entry.id)

        guard let original else {
            if record != nil { throw JournalRepositoryError.entryAlreadyExists(entry.id) }
            return try writeEntry(edited, key: key, store: store)
        }
        guard original.id == entry.id else { throw JournalRepositoryError.originalMismatch }

        if let record, record.unreadableRevision == nil,
            let blob = try store.blob(entry.id),
            case .entry(let stored)? = try? EntryCipher.open(blob, id: entry.id, revision: record.revision, key: key),
            stored == original
        {
            return try writeEntry(edited, key: key, store: store)
        }
        // Stale, deleted, unreadable or missing: keep the edit as a new entry; the original stays as it is.
        edited.id = UUID()
        edited.conflictOf = original.id
        return try writeEntry(edited, key: key, store: store)
    }

    private static func commitDelete(
        _ shown: Entry, now: Date, key: JournalKey, store: isolated LocalStore
    ) throws {
        guard let record = store.record(shown.id), record.unreadableRevision == nil,
            let blob = try store.blob(shown.id),
            case .entry(let stored)? = try? EntryCipher.open(
                blob, id: shown.id, revision: record.revision, key: key),
            stored == shown
        else { throw JournalRepositoryError.changedSinceShown }
        _ = try write(.deleted(id: shown.id, deletedAt: now), id: shown.id, key: key, store: store)
    }

    private static func writeEntry(_ entry: Entry, key: JournalKey, store: isolated LocalStore) throws -> Entry {
        guard case .entry(let stored) = try write(.entry(entry), id: entry.id, key: key, store: store) else {
            preconditionFailure("an entry payload reads back as an entry")
        }
        return stored
    }

    /// The local-edit revision rule: new entry = revision 1, base 0; otherwise revision + 1 (always) and
    /// base = dirty ? base : revision. Always dirty, always with the content hash. Returns the payload as it
    /// reads back (dates at the stored precision).
    private static func write(
        _ payload: EntryPayload, id: UUID, key: JournalKey, store: isolated LocalStore
    ) throws -> EntryPayload {
        let canonical = try JournalJSON.decode(EntryPayload.self, from: try JournalJSON.encode(payload))
        let record = store.record(id)
        let revision = (record?.revision ?? 0) + 1
        let base = record.map { $0.dirty ? $0.baseRevision : $0.revision } ?? 0
        let blob = try EntryCipher.seal(canonical, id: id, revision: revision, key: key)
        try store.put(
            id: id, revision: revision, baseRevision: base, blob: blob, dirty: true,
            contentHash: try canonical.contentHash(key: key))
        return canonical
    }
}
