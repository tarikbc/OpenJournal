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
    /// Entries left as they are and not sent: refused with a conflict again after the extra pull, refused as
    /// `.tooLarge` or `.badRequest`, held back because the server has a newer version this app cannot read,
    /// or a conflicting local version that does not open. Retried on the next sync.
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

    fileprivate mutating func reject(_ id: UUID) {
        if !rejected.contains(id) { rejected.append(id) }
    }

    fileprivate mutating func noteUnreadable(_ id: UUID) {
        if !unreadable.contains(id) { unreadable.append(id) }
    }
}

/// Pulls the server's changes into the local store, then pushes local edits (design 6.3/6.4, spec/FORMAT.md).
///
/// The engine never overwrites an edit silently: when the server's version and a local edit both moved on,
/// it keeps both, the local one as a new entry with `conflictOf` set.
///
/// A server restored from an older snapshot (or reset) reports a new feed id. The engine then pulls everything
/// again and pushes back what the restored server lacks or holds at a lower revision (spec/FORMAT.md "Feed id").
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
    /// Transport and auth errors are rethrown; every change already applied stays saved and dirty entries stay dirty.
    public func sync(key: JournalKey) async throws -> SyncReport {
        await beginExclusive()
        defer { endExclusive() }

        var report = SyncReport()
        try await pull(key: key, into: &report)
        let conflicted = try await pushDirty(key: key, into: &report)
        if !conflicted.isEmpty {
            try await pull(key: key, into: &report)
            for id in try await pushDirty(key: key, into: &report) { report.reject(id) }
        }
        return report
    }

    // MARK: Pull

    private typealias Feed = (changes: [Change], cursor: Int64, feedId: String)

    /// Applies every change after the stored cursor in seq order. The cursor moves only after all of them are stored;
    /// if one fails, the error is rethrown and the next sync pulls them again (applying a change twice is harmless).
    ///
    /// The server was restored or reset when its feed id differs from the stored one (a nil stored id is a first
    /// sync, not a restore) or changes between two pages (`feedChanged`). Then the cursor goes back to 0, every
    /// change is pulled again with the same rules, and `markAfterRestore` marks what the restored server lacks.
    /// The new feed id is stored after that marking: from then on the re-push is recorded as dirty entries, which
    /// the push of this sync sends (or the next sync, if this push fails). A failure before that point leaves the
    /// old feed id, so the next sync handles the restore again.
    private func pull(key: JournalKey, into report: inout SyncReport) async throws {
        let since = await store.cursor
        let knownFeedId = await store.feedId
        var fromZero: Feed?
        do {
            let feed = try await api.allChanges(since: since)
            if knownFeedId == nil || knownFeedId == feed.feedId {
                try await applyChanges(feed.changes, key: key, into: &report)
                try await store.setSync(cursor: feed.cursor, feedId: feed.feedId)
                return
            }
            if since == 0 { fromZero = feed }
        } catch OpenJournalAPIError.feedChanged {
            // Restored between two pages of this pull: start again from 0 below.
        }

        report.restored = true
        try await store.resetCursor()
        let feed: Feed
        if let fromZero { feed = fromZero } else { feed = try await api.allChanges(since: 0) }
        try await applyChanges(feed.changes, key: key, into: &report)
        var held: [UUID: UInt64] = [:]
        for change in feed.changes { held[change.id] = max(held[change.id] ?? 0, change.revision) }
        try await Self.markAfterRestore(held: held, store: store)
        try await store.setSync(cursor: feed.cursor, feedId: feed.feedId)
    }

    private func applyChanges(_ changes: [Change], key: JournalKey, into report: inout SyncReport) async throws {
        for change in changes.sorted(by: { $0.seq < $1.seq }) {
            switch try await Self.apply(change, key: key, store: store) {
            case .stored:
                report.pulled += 1
            case .keptBoth(let copy, let incomingOpens):
                if let copy { report.conflictCopies.append(copy) }
                if incomingOpens { report.pulled += 1 } else { report.noteUnreadable(change.id) }
            case .unreadable:
                report.noteUnreadable(change.id)
            case .rejected:
                report.reject(change.id)
            case .ignored, .confirmed, .willRepush:
                break
            }
        }
    }

    /// After the full pull from a restored server, in one store step:
    /// - An entry the server lacks is marked dirty with base 0, so it is pushed again from revision 1. A mark on it
    ///   is cleared first: the server holds no revision of it, so the mark would only hold that push back.
    /// - A mark above the base is cleared when the server no longer holds a revision above the base (it lost the
    ///   revision this device could not read). A mark the server still backs stays.
    /// Entries the server holds at a lower revision were already marked by the pull rules (rollback rule).
    /// `held` is the revision of each entry in the restored feed.
    private static func markAfterRestore(held: [UUID: UInt64], store: isolated LocalStore) throws {
        for id in store.ids() {
            guard let record = store.record(id) else { continue }
            guard let serverRevision = held[id] else {
                if record.unreadableRevision != nil { try store.clearUnreadable(id: id) }
                if !record.dirty || record.baseRevision != 0 { try store.markDirty(id: id, baseRevision: 0) }
                continue
            }
            if let mark = record.unreadableRevision, mark > record.baseRevision,
                serverRevision <= record.baseRevision
            {
                try store.clearUnreadable(id: id)
            }
        }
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
        /// The incoming blob does not open with this key. A local version was kept, or the blob is stored, marked.
        case unreadable
        /// Conflict: the local edit was kept as a new entry (nil for a local deletion), the incoming one stored
        /// under the original id (marked unreadable when it does not open).
        case keptBoth(copy: UUID?, incomingOpens: Bool)
        /// Conflict, but the local version does not open and cannot be copied: kept as it is, marked, never pushed.
        case rejected
    }

    /// The pull rules for one change. Decides by revisions first; opens the incoming blob only when it would be
    /// taken or when the server is behind this device (see `cleanServerBehind` and `dirtyServerBehind`). Runs on
    /// the store's executor without suspending, so no local edit can land between reading the record and writing
    /// the result.
    private static func apply(_ change: Change, key: JournalKey, store: isolated LocalStore) throws -> Outcome {
        let id = change.id
        let incoming = change.revision

        // Rule 2: a new entry. One that does not open is kept too (clean, so never pushed), for a later
        // app version or the right key.
        guard let local = store.record(id) else {
            try storeIncoming(change, store: store)
            if opens(change, key: key) { return .stored }
            try store.markUnreadable(id: id, serverRevision: incoming)
            return .unreadable
        }

        if local.dirty {
            // Rule 4: a local edit waits to be pushed.
            let localBlob = try store.blob(id)
            if incoming <= local.baseRevision {
                return try dirtyServerBehind(change, local: local, localBlob: localBlob, key: key, store: store)
                    ?? .ignored
            }
            if localBlob == change.blob {
                try store.markClean(id: id, revision: incoming, pushedBlob: change.blob)
                return .confirmed
            }
            return try keepBoth(change, local: local, localBlob: localBlob, key: key, store: store)
        }

        // Rule 3: the local copy is clean.
        if incoming > local.revision {
            guard opens(change, key: key) else {
                // Rule 1: keep the local version. The mark stops later local edits from being pushed over it.
                try store.markUnreadable(id: id, serverRevision: incoming)
                return .unreadable
            }
            try storeIncoming(change, store: store)
            return .stored
        }
        let localBlob = try store.blob(id)
        if incoming < local.revision {
            let kept = try cleanServerBehind(change, local: local, localBlob: localBlob, key: key, store: store)
            if let kept { return kept }
            // Rollback rule: never go back to an older revision; push ours again.
            try store.markDirty(id: id, baseRevision: incoming)
            return .willRepush
        }
        if localBlob == change.blob { return .ignored }
        // Same revision, other bytes: keep both, as in rule 4. This holds when the incoming blob does not open
        // too; keeping only the local version would let a local edit on base R (which clears the mark) be
        // pushed over the server's unreadable revision R.
        return try keepBoth(change, local: local, localBlob: localBlob, key: key, store: store)
    }

    // MARK: The server is behind this device

    // A restored server holds older versions than this device. Normally ours is pushed again (base + 1). But it may
    // also hold another device's edit, made after the restore on top of an older version; pushing ours would
    // overwrite that edit silently. Each helper returns nil when ours is to be pushed again, or the outcome of
    // keeping both (`keepBoth`).

    /// Clean copy, server at a lower revision. Both are kept when the incoming version was saved later than ours
    /// (`updatedAt`, or `deletedAt` for a deletion), or when it does not open (they cannot be compared).
    /// Our version that does not open cannot be compared or copied: it is marked and kept as it is (`keepBoth`),
    /// so it is never pushed.
    private static func cleanServerBehind(
        _ change: Change, local: LocalRecord, localBlob: Data?, key: JournalKey, store: isolated LocalStore
    ) throws -> Outcome? {
        guard let localBlob else { throw LocalStoreError.unknownEntry(change.id) }
        guard let ours = try? EntryCipher.open(localBlob, id: change.id, revision: local.revision, key: key) else {
            return try keepBoth(change, local: local, localBlob: localBlob, key: key, store: store)
        }
        return try keepBothIfLater(change, than: ours, local: local, localBlob: localBlob, key: key, store: store)
    }

    /// Local edit, server at or below its base. The edit is judged against the version it builds on (the base
    /// blob), not against itself: an edit made offline after a restore is later than another device's
    /// post-restore edit, yet it was built on the old version.
    /// - The incoming bytes are the base blob: this is our base. Ours is pushed.
    /// - The same revision as the base, other bytes: another version at our base revision. Both are kept.
    /// - A lower revision than the base: both are kept when the incoming version was saved later than the base
    ///   version, or does not open. Otherwise it is an older version that our base replaced, and ours is pushed.
    /// - No base blob (a new local entry, or one that sync marked dirty), or a base that does not open: the
    ///   incoming version is compared with the local edit instead.
    /// A local edit that does not open keeps the push rules (sent as it is at base + 1, or rejected when it would
    /// need sealing again): it cannot be copied, and a mark at or below its base could not hold it back.
    private static func dirtyServerBehind(
        _ change: Change, local: LocalRecord, localBlob: Data?, key: JournalKey, store: isolated LocalStore
    ) throws -> Outcome? {
        guard let localBlob else { throw LocalStoreError.unknownEntry(change.id) }
        let baseBlob = try store.baseBlob(change.id)
        if baseBlob == change.blob { return nil }
        guard let ours = try? EntryCipher.open(localBlob, id: change.id, revision: local.revision, key: key) else {
            return nil
        }
        if baseBlob != nil, change.revision == local.baseRevision {
            return try keepBoth(change, local: local, localBlob: localBlob, key: key, store: store)
        }
        let base = baseBlob.flatMap {
            try? EntryCipher.open($0, id: change.id, revision: local.baseRevision, key: key)
        }
        return try keepBothIfLater(
            change, than: base ?? ours, local: local, localBlob: localBlob, key: key, store: store)
    }

    /// Keeps both when the incoming version was saved later than `reference`, or does not open.
    private static func keepBothIfLater(
        _ change: Change, than reference: EntryPayload, local: LocalRecord, localBlob: Data, key: JournalKey,
        store: isolated LocalStore
    ) throws -> Outcome? {
        if let theirs = try? EntryCipher.open(change.blob, id: change.id, revision: change.revision, key: key),
            savedAt(theirs) <= savedAt(reference)
        {
            return nil
        }
        return try keepBoth(change, local: local, localBlob: localBlob, key: key, store: store)
    }

    private static func savedAt(_ payload: EntryPayload) -> Date {
        switch payload {
        case .entry(let entry): entry.updatedAt
        case .deleted(_, let deletedAt): deletedAt
        }
    }

    private static func opens(_ change: Change, key: JournalKey) -> Bool {
        (try? EntryCipher.open(change.blob, id: change.id, revision: change.revision, key: key)) != nil
    }

    /// Keeps the local payload as a new entry (revision 1, base 0, dirty, `conflictOf` = the original id),
    /// then stores the incoming blob under the original id (clean; marked unreadable when it does not open).
    /// A local deletion is dropped: the incoming edit wins and nothing is lost. The copy is written first,
    /// so a crash in between can leave a duplicate copy but never loses the local edit.
    /// A local version that does not open cannot be copied: it is kept as it is and marked with the incoming
    /// revision, so it is never pushed over the server's version.
    private static func keepBoth(
        _ change: Change, local: LocalRecord, localBlob: Data?, key: JournalKey, store: isolated LocalStore
    ) throws -> Outcome {
        guard let localBlob else { throw LocalStoreError.unknownEntry(change.id) }
        guard let payload = try? EntryCipher.open(localBlob, id: change.id, revision: local.revision, key: key)
        else {
            try store.markUnreadable(id: change.id, serverRevision: change.revision)
            return .rejected
        }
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
        if opens(change, key: key) { return .keptBoth(copy: copyID, incomingOpens: true) }
        try store.markUnreadable(id: change.id, serverRevision: change.revision)
        return .keptBoth(copy: copyID, incomingOpens: false)
    }

    private static func storeIncoming(_ change: Change, store: isolated LocalStore) throws {
        try store.put(
            id: change.id, revision: change.revision, baseRevision: change.revision, blob: change.blob, dirty: false)
    }

    // MARK: Push

    /// Pushes every dirty entry once, in id order, at revision `baseRevision + 1`. Returns the ids refused with
    /// a conflict. Entries that must not or cannot be sent go to `report.rejected` and the push goes on with the
    /// next id: a record whose `unreadableRevision` is above its base (never pushed over a server version this
    /// app cannot read), a local version that does not open, `.tooLarge` and `.badRequest`. Ids already
    /// rejected in this sync are skipped. Transport and auth errors stop the push and are rethrown; entries
    /// not yet pushed stay dirty.
    private func pushDirty(key: JournalKey, into report: inout SyncReport) async throws -> [UUID] {
        var conflicted: [UUID] = []
        for id in await store.dirtyIDs().sorted(by: { $0.uuidString < $1.uuidString })
        where !report.rejected.contains(id) {
            let pending: Pending
            switch try await Self.pending(id, key: key, store: store) {
            case nil:
                continue
            case .blocked?, .unopenable?:
                report.reject(id)
                continue
            case .ready(let ready)?:
                pending = ready
            }
            do {
                _ = try await api.putEntry(id: id, revision: pending.revision, blob: pending.blob)
            } catch OpenJournalAPIError.conflict {
                conflicted.append(id)
                continue
            } catch OpenJournalAPIError.tooLarge, OpenJournalAPIError.badRequest {
                report.reject(id)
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

    private enum PushState: Sendable {
        case ready(Pending)
        /// The server holds a newer revision this app cannot read; this edit does not build on it.
        case blocked
        /// The local version does not open, so it cannot be sealed again at `baseRevision + 1`.
        case unopenable
    }

    /// Picks what to push, in one store step. The revision is always `baseRevision + 1` (spec/FORMAT.md:
    /// clients send base + 1): the server only checks "greater than current", so a higher local revision
    /// would be accepted over another device's edit pushed after our pull, and that edit would be lost.
    /// A record edited more than once (revision above base + 1) is sealed again at base + 1 and stored
    /// (still dirty, base unchanged) before it is sent, so a retry sends the same bytes. Local revisions stay
    /// unique: a revision above base + 1 was never sent, because every push goes out at base + 1.
    private static func pending(_ id: UUID, key: JournalKey, store: isolated LocalStore) throws -> PushState? {
        guard let record = store.record(id), record.dirty, let blob = try store.blob(id) else { return nil }
        if let unreadable = record.unreadableRevision, unreadable > record.baseRevision { return .blocked }
        let revision = record.baseRevision + 1
        if record.revision == revision { return .ready(Pending(revision: revision, blob: blob)) }
        guard let resealed = try? reseal(blob, id: id, from: record.revision, to: revision, key: key) else {
            return .unopenable
        }
        try store.put(id: id, revision: revision, baseRevision: record.baseRevision, blob: resealed, dirty: true)
        return .ready(Pending(revision: revision, blob: resealed))
    }

    /// Seals the same payload bytes again at another revision (the revision is part of the blob's AAD).
    /// The plaintext is not decoded, so nothing in it can change.
    private static func reseal(_ blob: Data, id: UUID, from: UInt64, to: UInt64, key: JournalKey) throws -> Data {
        try checkKeyVersion(of: blob, key: key)
        let aadID = id.uuidString.lowercased()
        let payload = try SealedBlob.open(blob, key: key.symmetricKey, kind: .entry, id: aadID, revision: from)
        return try SealedBlob.seal(
            payload, key: key.symmetricKey, keyVersion: key.keyVersion, kind: .entry, id: aadID, revision: to)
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
