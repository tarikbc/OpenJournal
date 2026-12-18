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
///
/// `load()` decrypts every entry; a save or a delete changes only its own entry in `entries` and `unsyncedIDs`.
/// Each read and write carries the store's generation (`LocalStore.generation`), so what is shown never goes back:
/// a load that read the store before the load shown now is dropped, and a save or delete shown after a running
/// load read the store is shown again on top of that load.
/// Nothing here logs entry contents or keys.
@MainActor @Observable
public final class JournalRepository {
    /// Every stored entry that opens and is not deleted: `day` descending, then `createdAt` descending.
    public private(set) var entries: [Entry] = []
    /// Stored entries that do not open (another key version or a newer schema). They stay in the store.
    public private(set) var unreadableCount = 0
    public private(set) var lastSync: SyncReport?
    /// Ids of stored entries with a local edit the server does not have yet (read with the entries in `load()`;
    /// `save` and `delete` add theirs).
    public private(set) var unsyncedIDs: Set<UUID> = []

    @ObservationIgnored private let store: LocalStore
    @ObservationIgnored private let engine: SyncEngine
    @ObservationIgnored private var key: JournalKey?
    @ObservationIgnored private let now: @Sendable () -> Date
    /// The store generation the shown load read at. A load that read at an older one is dropped.
    @ObservationIgnored private var loadedGeneration: UInt64 = 0
    /// Loads started and not finished.
    @ObservationIgnored private var runningLoads = 0
    /// Saves and deletes shown while a load runs, by id, with the store generation of their write (nil entry: hidden).
    /// A load that read the store before such a write shows it again on top of what it read.
    @ObservationIgnored private var editsDuringLoad: [UUID: (generation: UInt64, entry: Entry?)] = [:]
    /// Runs in `load()` between the store read and showing it (for tests).
    @ObservationIgnored var afterLoadRead: (@MainActor () async -> Void)?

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
        editsDuringLoad = [:]
    }

    /// Reads every stored blob, and the unsynced ids with them, in one store step. Blobs that do not open are
    /// counted, not thrown. Does nothing when closed. A load that read the store before the load shown now is
    /// dropped (an older load never replaces a newer one).
    public func load() async throws {
        guard let key else { return }
        runningLoads += 1
        defer {
            runningLoads -= 1
            // Every later load reads the store after these writes, so it shows them.
            if runningLoads == 0 { editsDuringLoad = [:] }
        }
        let read = try await Self.readAll(key: key, store: store)
        if let afterLoadRead { await afterLoadRead() }
        guard self.key != nil, read.generation >= loadedGeneration else { return }
        loadedGeneration = read.generation
        var shown = read.entries
        var unsynced = read.unsynced
        for (id, edit) in editsDuringLoad where edit.generation > read.generation {
            Self.place(edit.entry, id: id, in: &shown)
            unsynced.insert(id)
        }
        entries = shown
        unreadableCount = read.unreadable
        unsyncedIDs = unsynced
    }

    /// Saves `entry` as a local edit and returns what was stored (`updatedAt` set to now).
    /// `original` is the entry value the editor opened (`nil` for a new entry); an editor that saves again
    /// passes the returned entry as its next `original`. If the stored entry no longer equals `original`
    /// (a sync changed it, it was deleted, it does not open) or the server holds a version this app cannot read,
    /// the edit is stored as a new entry with `conflictOf` = the original id, and that copy is returned.
    /// Only the stored entry changes in `entries` (no reload).
    @discardableResult
    public func save(_ entry: Entry, original: Entry?) async throws -> Entry {
        guard let key else { throw JournalRepositoryError.closed }
        let saved = try await Self.commitSave(entry, original: original, now: now(), key: key, store: store)
        show(saved.entry, id: saved.entry.id, generation: saved.generation)
        return saved.entry
    }

    /// True when the server holds a revision of this entry that this app could not open
    /// (`LocalRecord.unreadableRevision`). The entry shows its older, readable version, and `save(_:original:)` of it
    /// always becomes a copy, so automatic changes (such as linking a photo) must skip it. False for an unknown id.
    /// Reads only sync bookkeeping, never a blob.
    public func hasUnreadableRevision(_ id: UUID) async -> Bool {
        await store.record(id)?.unreadableRevision != nil
    }

    /// Stores `entry` as a local edit over `shown`, only when the stored entry is still exactly `shown` (the rule of
    /// `delete(_:)`): unlike `save(_:original:)`, it never makes a copy. For an editor that puts an entry back as it
    /// was. Throws `JournalRepositoryError.changedSinceShown` and changes nothing when the stored payload is no longer
    /// `.entry(shown)` (another device's edit was pulled, it does not open, it was deleted) or the record has an
    /// `unreadableRevision`; throws `originalMismatch` when the ids differ. Returns what was stored (`updatedAt` set to
    /// now). Only that entry changes in `entries` (no reload).
    @discardableResult
    public func replace(_ shown: Entry, with entry: Entry) async throws -> Entry {
        guard let key else { throw JournalRepositoryError.closed }
        guard shown.id == entry.id else { throw JournalRepositoryError.originalMismatch }
        let saved = try await Self.commitReplace(shown, with: entry, now: now(), key: key, store: store)
        show(saved.entry, id: saved.entry.id, generation: saved.generation)
        return saved.entry
    }

    /// Stores a `.deleted` payload for `shown.id` as a local edit. Throws `JournalRepositoryError.changedSinceShown`
    /// and changes nothing when the stored payload is no longer exactly `.entry(shown)` (another device's edit was
    /// pulled, it does not open, it was deleted) or the record has an `unreadableRevision`.
    /// Only that entry leaves `entries` (no reload).
    public func delete(_ shown: Entry) async throws {
        guard let key else { throw JournalRepositoryError.closed }
        let generation = try await Self.commitDelete(shown, now: now(), key: key, store: store)
        show(nil, id: shown.id, generation: generation)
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

    /// Shows one local edit, written at store generation `generation`: the entry (nil when deleted) replaces the
    /// one with `id`, and `id` is unsynced. A load shown already read the store after that write, so it shows the
    /// edit (or a later version), and the edit is skipped. Nothing is shown when closed.
    private func show(_ entry: Entry?, id: UUID, generation: UInt64) {
        guard key != nil, generation > loadedGeneration else { return }
        Self.place(entry, id: id, in: &entries)
        unsyncedIDs.insert(id)
        if runningLoads > 0 { editsDuringLoad[id] = (generation, entry) }
    }

    /// Removes the entry with `id` from `list`, then puts `entry` (when not nil) in its sorted place.
    private static func place(_ entry: Entry?, id: UUID, in list: inout [Entry]) {
        if let index = list.firstIndex(where: { $0.id == id }) { list.remove(at: index) }
        guard let entry else { return }
        var low = 0
        var high = list.count
        while low < high {
            let middle = (low + high) / 2
            if precedes(list[middle], entry) { low = middle + 1 } else { high = middle }
        }
        list.insert(entry, at: low)
    }

    /// The order of `entries`: `day` descending, then `createdAt` descending, then id.
    nonisolated private static func precedes(_ a: Entry, _ b: Entry) -> Bool {
        if a.day != b.day { return a.day > b.day }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return a.id.uuidString < b.id.uuidString
    }

    // MARK: Store steps (one isolated step each)

    private struct Snapshot: Sendable {
        var entries: [Entry]
        var unreadable: Int
        var unsynced: Set<UUID>
        /// `LocalStore.generation` at the read.
        var generation: UInt64
    }

    private static func readAll(key: JournalKey, store: isolated LocalStore) throws -> Snapshot {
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
        result.sort(by: precedes)
        return Snapshot(
            entries: result, unreadable: unreadable, unsynced: Set(store.dirtyIDs()), generation: store.generation)
    }

    /// Returns what was stored and the store generation after the write.
    private static func commitSave(
        _ entry: Entry, original: Entry?, now: Date, key: JournalKey, store: isolated LocalStore
    ) throws -> (entry: Entry, generation: UInt64) {
        var edited = entry
        edited.updatedAt = now
        let record = store.record(entry.id)

        guard let original else {
            if record != nil { throw JournalRepositoryError.entryAlreadyExists(entry.id) }
            return (try writeEntry(edited, key: key, store: store), store.generation)
        }
        guard original.id == entry.id else { throw JournalRepositoryError.originalMismatch }

        if let record, record.unreadableRevision == nil,
            let blob = try store.blob(entry.id),
            case .entry(let stored)? = try? EntryCipher.open(blob, id: entry.id, revision: record.revision, key: key),
            stored == original
        {
            return (try writeEntry(edited, key: key, store: store), store.generation)
        }
        // Stale, deleted, unreadable or missing: keep the edit as a new entry; the original stays as it is.
        edited.id = UUID()
        edited.conflictOf = original.id
        return (try writeEntry(edited, key: key, store: store), store.generation)
    }

    /// Returns the store generation after the write.
    private static func commitDelete(
        _ shown: Entry, now: Date, key: JournalKey, store: isolated LocalStore
    ) throws -> UInt64 {
        guard try isStored(shown, key: key, store: store) else { throw JournalRepositoryError.changedSinceShown }
        _ = try write(.deleted(id: shown.id, deletedAt: now), id: shown.id, key: key, store: store)
        return store.generation
    }

    /// Returns what was stored and the store generation after the write.
    private static func commitReplace(
        _ shown: Entry, with entry: Entry, now: Date, key: JournalKey, store: isolated LocalStore
    ) throws -> (entry: Entry, generation: UInt64) {
        guard try isStored(shown, key: key, store: store) else { throw JournalRepositoryError.changedSinceShown }
        var edited = entry
        edited.updatedAt = now
        return (try writeEntry(edited, key: key, store: store), store.generation)
    }

    /// True when the stored payload of `shown.id` is exactly `.entry(shown)` and the server holds no revision of it
    /// that this app cannot read.
    private static func isStored(_ shown: Entry, key: JournalKey, store: isolated LocalStore) throws -> Bool {
        guard let record = store.record(shown.id), record.unreadableRevision == nil,
            let blob = try store.blob(shown.id),
            case .entry(let stored)? = try? EntryCipher.open(blob, id: shown.id, revision: record.revision, key: key)
        else { return false }
        return stored == shown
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
