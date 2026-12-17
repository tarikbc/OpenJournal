import Foundation

/// What one `SyncEngine.sync(key:)` call did.
public struct SyncReport: Equatable, Sendable {
    /// Incoming changes stored locally. A conflict counts once. Unreadable changes are counted in `unreadable` only.
    public var pulled: Int
    /// Successful `putEntry` calls.
    public var pushed: Int
    /// New entries made to keep a local edit that conflicted with the server's version (`Entry.conflictOf` is set).
    public var conflictCopies: [UUID]
    /// Entries whose server version this device cannot open. The local copy was kept.
    public var unreadable: [UUID]
    /// Dirty entries the server refused with a conflict again after the extra pull. They stay dirty.
    public var rejected: [UUID]
    /// The server was restored or reset (spec/FORMAT.md "Feed id").
    public var restored: Bool

    public init(
        pulled: Int = 0, pushed: Int = 0, conflictCopies: [UUID] = [], unreadable: [UUID] = [],
        rejected: [UUID] = [], restored: Bool = false
    ) {
        self.pulled = pulled
        self.pushed = pushed
        self.conflictCopies = conflictCopies
        self.unreadable = unreadable
        self.rejected = rejected
        self.restored = restored
    }
}

/// Pulls the server's changes into the local store, then pushes local edits (design 6.3/6.4, spec/FORMAT.md).
///
/// The engine never overwrites an edit silently: when the server's version and a local edit both moved on,
/// it keeps both, the local one as a new entry with `conflictOf` set.
///
/// Every decision about one entry reads and writes the store in one step on the store's executor
/// (the helpers take an `isolated LocalStore`), so a local edit saved while a sync runs is never
/// overwritten by a decision made from an older record. Calls to `sync(key:)` run one at a time.
/// Nothing here logs entry contents, keys or blobs.
public actor SyncEngine {
    private let api: any JournalAPI
    private let store: LocalStore
    private var isSyncing = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(api: any JournalAPI, store: LocalStore) {
        self.api = api
        self.store = store
    }

    /// Pull, then push. If the server refuses a push with a conflict, one more pull turns it into a
    /// conflict copy and the remaining dirty entries are pushed once more.
    /// Network errors are rethrown; every change already applied stays saved and dirty entries stay dirty.
    public func sync(key: JournalKey) async throws -> SyncReport {
        await beginExclusive()
        defer { endExclusive() }

        var report = SyncReport()
        try await pull(key: key, into: &report)
        let conflicted = try await pushDirty(into: &report)
        if !conflicted.isEmpty {
            try await pull(key: key, into: &report)
            report.rejected = try await pushDirty(into: &report)
        }
        return report
    }

    // MARK: Pull

    /// Applies every change after the stored cursor in seq order. The cursor moves only after all of them are stored;
    /// if one fails, the error is rethrown and the next sync pulls them again (applying a change twice is harmless).
    private func pull(key: JournalKey, into report: inout SyncReport) async throws {
        let cursor = await store.cursor
        let result = try await api.allChanges(since: cursor)
        for change in result.changes.sorted(by: { $0.seq < $1.seq }) {
            switch try await Self.apply(change, key: key, store: store) {
            case .stored:
                report.pulled += 1
            case .keptBoth(let copy):
                report.pulled += 1
                if let copy { report.conflictCopies.append(copy) }
            case .unreadable:
                if !report.unreadable.contains(change.id) { report.unreadable.append(change.id) }
            case .ignored, .confirmed, .willRepush:
                break
            }
        }
        try await store.setSync(cursor: result.cursor, feedId: result.feedId)
    }

    private enum Outcome: Sendable {
        /// The incoming version replaced the local one (or is new).
        case stored
        /// Nothing to do: already stored or already built on.
        case ignored
        /// The incoming blob is our own earlier push whose response was lost.
        case confirmed
        /// The server holds an older revision than ours (rollback rule): ours is pushed again.
        case willRepush
        /// The incoming blob does not open with this key.
        case unreadable
        /// Conflict: the local edit was kept as a new entry (nil for a local deletion), the incoming one stored.
        case keptBoth(copy: UUID?)
    }

    /// The pull rules for one change. Runs on the store's executor without suspending, so no local edit
    /// can land between reading the record and writing the result.
    private static func apply(_ change: Change, key: JournalKey, store: isolated LocalStore) throws -> Outcome {
        let id = change.id
        let incoming = change.revision
        let local = store.record(id)

        // Rule 1: a blob this device cannot open never replaces the local copy.
        guard (try? EntryCipher.open(change.blob, id: id, revision: incoming, key: key)) != nil else {
            if local == nil {
                // Kept (clean, never pushed) so a later app version or the right key can read it.
                try store.put(id: id, revision: incoming, baseRevision: incoming, blob: change.blob, dirty: false)
            }
            try store.markUnreadable(id: id, serverRevision: incoming)
            return .unreadable
        }

        // Rule 2: a new entry.
        guard let local else {
            try storeIncoming(change, store: store)
            return .stored
        }

        if local.dirty {
            // Rule 4: a local edit waits to be pushed.
            if incoming <= local.baseRevision { return .ignored }
            let localBlob = try store.blob(id)
            if localBlob == change.blob {
                try store.markClean(id: id, revision: incoming, pushedBlob: change.blob)
                return .confirmed
            }
            return .keptBoth(copy: try keepBoth(change, local: local, localBlob: localBlob, key: key, store: store))
        }

        // Rule 3: the local copy is clean.
        if incoming > local.revision {
            try storeIncoming(change, store: store)
            return .stored
        }
        if incoming < local.revision {
            // Rollback rule: never go back to an older revision; push ours again.
            try store.markDirty(id: id, baseRevision: incoming)
            return .willRepush
        }
        let localBlob = try store.blob(id)
        if localBlob == change.blob { return .ignored }
        return .keptBoth(copy: try keepBoth(change, local: local, localBlob: localBlob, key: key, store: store))
    }

    /// Keeps the local payload as a new entry (revision 1, base 0, dirty, `conflictOf` = the original id),
    /// then stores the incoming version under the original id. A local deletion is dropped: the incoming
    /// edit wins and nothing is lost. The copy is written first, so a crash in between can leave a
    /// duplicate copy but never loses the local edit.
    private static func keepBoth(
        _ change: Change, local: LocalRecord, localBlob: Data?, key: JournalKey, store: isolated LocalStore
    ) throws -> UUID? {
        guard let localBlob else { throw LocalStoreError.unknownEntry(change.id) }
        // A local version that does not open cannot be copied: throw (the sync stops, the cursor stays)
        // rather than replace it.
        let payload = try EntryCipher.open(localBlob, id: change.id, revision: local.revision, key: key)
        var copyID: UUID?
        if case .entry(var entry) = payload {
            let newID = UUID()
            entry.id = newID
            entry.conflictOf = change.id
            entry.updatedAt = Date()
            let sealed = try EntryCipher.seal(.entry(entry), id: newID, revision: 1, key: key)
            try store.put(id: newID, revision: 1, baseRevision: 0, blob: sealed, dirty: true)
            copyID = newID
        }
        try storeIncoming(change, store: store)
        return copyID
    }

    private static func storeIncoming(_ change: Change, store: isolated LocalStore) throws {
        try store.put(
            id: change.id, revision: change.revision, baseRevision: change.revision, blob: change.blob, dirty: false)
    }

    // MARK: Push

    /// Pushes every dirty entry once, in id order, at its own revision. Returns the ids refused with a conflict.
    /// Any other error stops the push and is rethrown; entries not yet pushed stay dirty.
    private func pushDirty(into report: inout SyncReport) async throws -> [UUID] {
        var conflicted: [UUID] = []
        for id in await store.dirtyIDs().sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let pending = try await Self.pending(id, store: store) else { continue }
            do {
                _ = try await api.putEntry(id: id, revision: pending.revision, blob: pending.blob)
            } catch OpenJournalAPIError.conflict {
                conflicted.append(id)
                continue
            }
            report.pushed += 1
            try await Self.didPush(id, pending, store: store)
        }
        return conflicted
    }

    private struct Pending: Sendable {
        let revision: UInt64
        let blob: Data
    }

    /// Reads revision and blob in one step, so they always belong together.
    private static func pending(_ id: UUID, store: isolated LocalStore) throws -> Pending? {
        guard let record = store.record(id), record.dirty, let blob = try store.blob(id) else { return nil }
        return Pending(revision: record.revision, blob: blob)
    }

    /// Marks the entry clean if it still holds the pushed revision and blob. If a local edit landed during
    /// the push, the entry stays dirty; that edit builds on the pushed revision, which the server now holds,
    /// so its base moves up to it (otherwise the next pull would see our own push as a conflict).
    private static func didPush(_ id: UUID, _ pushed: Pending, store: isolated LocalStore) throws {
        try store.markClean(id: id, revision: pushed.revision, pushedBlob: pushed.blob)
        if let record = store.record(id), record.dirty, record.revision > pushed.revision,
            record.baseRevision < pushed.revision
        {
            try store.markDirty(id: id, baseRevision: pushed.revision)
        }
    }

    // MARK: One sync at a time

    /// The actor is re-entrant across `await`, so a second `sync` would interleave with a running one.
    /// Callers queue here in order instead.
    private func beginExclusive() async {
        guard isSyncing else {
            isSyncing = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func endExclusive() {
        if waiting.isEmpty {
            isSyncing = false
        } else {
            // Hand the turn straight to the next caller; `isSyncing` stays true.
            waiting.removeFirst().resume()
        }
    }
}
