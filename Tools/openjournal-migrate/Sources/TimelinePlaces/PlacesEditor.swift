import Foundation
import OpenJournalCore

/// The OpenJournal server calls the places command makes: Core's sync calls, pairing and the
/// keyring. `OpenJournalClient` is the real one; tests use a fake.
public protocol PlacesServer: JournalAPI {
    func pair(code: String, deviceName: String) async throws -> PairResult
    /// Nil when the server has no keyring yet (the journal is not set up).
    func keyring() async throws -> Keyring?
}

extension OpenJournalClient: PlacesServer {}

public enum PlacesWriteError: Error, Equatable, Sendable {
    /// A put through `ReadOnlyJournalAPI` (a dry run). Nothing was sent.
    case writeInDryRun
    /// The pull before the edits found a server restored from a backup (or reset). No entry was
    /// edited.
    case serverRestored
}

/// The server of a dry run: pulls through `base`; every put throws `writeInDryRun` and never
/// reaches `base`.
public struct ReadOnlyJournalAPI: JournalAPI {
    private let base: any JournalAPI

    public init(_ base: any JournalAPI) {
        self.base = base
    }

    public func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        try await base.allChanges(since: since, beforeNextPage: beforeNextPage)
    }

    public func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        try await base.changePages(since: since, beforeNextPage: beforeNextPage)
    }

    public func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        throw PlacesWriteError.writeInDryRun
    }
}

/// What happened to each edit. `changed + left` is the number of edits.
public struct EditCounts: Equatable, Sendable {
    /// The server holds the entry with its new places.
    public var changed: Int
    /// The app changed the entry before the edit (it has places now, another day or time zone, or
    /// it was deleted): not edited.
    public var changedDuringRun: Int
    /// The app changed the entry during the push: the server kept the app's version, and the
    /// places went to a conflict copy.
    public var conflict: Int
    /// The server refused the entry (for example too large). It is not changed.
    public var refused: Int
    /// The push stopped before the entry was sent. It is not changed.
    public var notSent: Int

    public init(changed: Int, changedDuringRun: Int, conflict: Int, refused: Int, notSent: Int) {
        self.changed = changed
        self.changedDuringRun = changedDuringRun
        self.conflict = conflict
        self.refused = refused
        self.notSent = notSent
    }

    /// The entries that did not get their places.
    public var left: Int { changedDuringRun + conflict + refused + notSent }

    public var line: String {
        "Changed: \(changed). Left alone: \(changedDuringRun) changed in the app during the run, \(conflict) conflict copies, \(refused) refused by the server, \(notSent) not sent."
    }
}

public struct EditOutcome: Sendable {
    public var counts: EditCounts
    /// The error of the push (nil when it ended). The entries it did not send are `notSent`.
    public var pushError: (any Error)?
    /// The pull of the push found a server restored from a backup (or reset): the push sync's
    /// report says `restored`. The edits were still sent; the app may hold changes the restored
    /// server lost.
    public var restored: Bool

    public init(counts: EditCounts, pushError: (any Error)?, restored: Bool = false) {
        self.counts = counts
        self.pushError = pushError
        self.restored = restored
    }
}

/// Writes the named places into the journal through Core's sync (Decisions 1 and 12), so Core's
/// revision checks and conflict copies keep every edit made in the app meanwhile. An entry gets
/// places only while it has none, with the same day and time zone as planned; only its `places`
/// change (and `updatedAt`, which `replace` sets, as for any edit). Says nothing.
@MainActor
public enum PlacesEditor {
    /// 1. Pulls (an error is thrown; nothing changed). A server restored from a backup throws
    ///    `PlacesWriteError.serverRestored` before any edit.
    /// 2. Edits each entry that still has no places and the planned day and time zone
    ///    (`JournalRepository.replace`); the others are `changedDuringRun`.
    /// 3. Pushes, when an entry was edited, and counts what became of each edited entry.
    ///
    /// `repository` must be the one the edits were planned from (the same store, engine and key):
    /// its first sync is then a pull of only what changed since the plan, and an entry's revision
    /// checks build on the version the plan saw.
    ///
    /// An edit with no places, or a second edit of the same entry, is skipped and counts as
    /// `changedDuringRun`, so `changed + left` stays the number of edits.
    ///
    /// After a throw, never sync this repository again: edits made before a `replace` error stay
    /// dirty in its store. The runner deletes the store.
    public static func apply(_ edits: [EntryEdit], repository: JournalRepository) async throws -> EditOutcome {
        if let error = await repository.sync() { throw error }
        if repository.lastSync?.restored == true { throw PlacesWriteError.serverRestored }

        var counts = EditCounts(changed: 0, changedDuringRun: 0, conflict: 0, refused: 0, notSent: 0)
        var replaced: [(id: UUID, places: [Place])] = []
        var seen = Set<UUID>()
        for edit in edits {
            guard !edit.places.isEmpty, seen.insert(edit.entryId).inserted else {
                counts.changedDuringRun += 1
                continue
            }
            guard let current = repository.entries.first(where: { $0.id == edit.entryId }),
                current.places.isEmpty, current.day == edit.day, current.timeZone == edit.timeZone
            else {
                counts.changedDuringRun += 1
                continue
            }
            var edited = current
            edited.places = edit.places
            do {
                let stored = try await repository.replace(current, with: edited)
                replaced.append((edit.entryId, stored.places))
            } catch JournalRepositoryError.changedSinceShown {
                counts.changedDuringRun += 1
            }
        }
        guard !replaced.isEmpty else { return EditOutcome(counts: counts, pushError: nil) }

        let pushError = await repository.sync()
        // After an error, `lastSync` is an older report, and `unsyncedIDs` can be stale when `load()`
        // failed: the counts are then conservative (an entry that reached the server can count as not
        // sent). A rerun skips it.
        let rejected = Set((pushError == nil ? repository.lastSync?.rejected : nil) ?? [])
        let shown = Dictionary(repository.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, places) in replaced {
            if rejected.contains(id) {
                counts.refused += 1
            } else if repository.unsyncedIDs.contains(id) {
                counts.notSent += 1
            } else if shown[id]?.places == places {
                counts.changed += 1
            } else {
                // The app's version came first: the server kept it, and Core made a copy with the
                // places. It is a conflict copy only when that copy was sent.
                let copy = repository.entries.first { $0.conflictOf == id && $0.places == places }
                if let copy, rejected.contains(copy.id) {
                    counts.refused += 1
                } else if let copy, repository.unsyncedIDs.contains(copy.id) {
                    counts.notSent += 1
                } else {
                    counts.conflict += 1
                }
            }
        }
        // The push sync's report, only when it ended (after an error `lastSync` is an older report).
        let restored = pushError == nil && repository.lastSync?.restored == true
        return EditOutcome(counts: counts, pushError: pushError, restored: restored)
    }
}
