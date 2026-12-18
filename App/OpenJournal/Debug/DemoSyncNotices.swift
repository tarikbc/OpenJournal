#if DEBUG
import Foundation
import OpenJournalCore

/// A server that refuses the entries in `refused` as too large (`.tooLarge`), as a real server refuses a blob over
/// its size limit. The sync engine keeps such an entry and tries again at each sync. Everything else goes to `base`.
actor RejectingJournalAPI: JournalAPI {
    private let base: any JournalAPI
    private var refused: Set<UUID>

    init(_ base: any JournalAPI, refusing refused: Set<UUID>) {
        self.base = base
        self.refused = refused
    }

    /// From now on the server refuses `ids` only.
    func refuse(_ ids: Set<UUID>) {
        refused = ids
    }

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        try await base.allChanges(since: since, beforeNextPage: beforeNextPage)
    }

    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        try await base.changePages(since: since, beforeNextPage: beforeNextPage)
    }

    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        if refused.contains(id) { throw OpenJournalAPIError.tooLarge }
        return try await base.putEntry(id: id, revision: revision, blob: blob)
    }
}

/// The `-uitest-sync-notices` launch argument (with `-uitest-memory`): the first sync after the unlock makes a
/// conflict copy, finds an entry sealed with another journal key, and the server refuses one entry. Made-up entries
/// around today's journal day, for UI tests and screenshots of the sync notices.
enum DemoSyncNotices {
    static let lunchID = UUID(uuidString: "D0000000-0000-4000-8000-0000000000A1")!
    static let rideID = UUID(uuidString: "D0000000-0000-4000-8000-0000000000A2")!
    static let pagesID = UUID(uuidString: "D0000000-0000-4000-8000-0000000000A3")!
    static let otherKeyID = UUID(uuidString: "D0000000-0000-4000-8000-0000000000A4")!

    /// The entries the server refuses.
    static let refused: Set<UUID> = [rideID]

    /// The server's entries (revision 1): another device's version of the lunch, a normal entry, and an entry sealed
    /// with another journal key.
    static func serverSeed(key: JournalKey, now: Date) -> [(id: UUID, blob: Data)] {
        let lunch = entry(
            lunchID, daysAgo: 1, hour: 15, now: now, title: "Sunday lunch",
            body: "Lunch at Ana's with the cousins. Long table in the garden.")
        let pages = entry(
            pagesID, daysAgo: 0, hour: 7, now: now, title: "Morning pages",
            body: "Slept well. Coffee on the balcony before anyone woke up.")
        let other = entry(otherKeyID, daysAgo: 3, hour: 20, now: now, title: "Elsewhere", body: "Another journal.")
        var seed = DemoJournal.sealed([lunch, pages], key: key)
        if let blob = try? EntryCipher.seal(.entry(other), id: other.id, revision: 1, key: .generate()) {
            seed.append((other.id, blob))
        }
        return seed
    }

    /// Writes this iPhone's side into the store at `directory` before the app opens it: its own edit of the lunch, not
    /// sent yet (the server holds another version), and a new entry the server refuses. Waits until it is written.
    static func prepareStore(at directory: URL, key: JournalKey, now: Date) {
        let lunch = entry(
            lunchID, daysAgo: 1, hour: 15, now: now, title: "Sunday lunch",
            body: "Lunch at Ana's. Too much farofa, and the dog stole a pastel.")
        let ride = entry(
            rideID, daysAgo: 2, hour: 18, now: now, title: "Bike ride",
            body: "Along the river to the old bridge and back. One flat tyre.")
        // The main thread waits for the write: it runs at the main thread's quality of service (user-interactive),
        // so the wait is no priority inversion.
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: TaskPriority(rawValue: UInt8(QOS_CLASS_USER_INTERACTIVE.rawValue))) {
            try? await write([lunch, ride], to: directory, key: key)
            done.signal()
        }
        done.wait()
    }

    /// Each entry as a local edit: revision 1, base 0, not sent.
    private static func write(_ entries: [Entry], to directory: URL, key: JournalKey) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = try LocalStore(directory: directory)
        for entry in entries {
            let payload = try JournalJSON.decode(EntryPayload.self, from: JournalJSON.encode(EntryPayload.entry(entry)))
            let blob = try EntryCipher.seal(payload, id: entry.id, revision: 1, key: key)
            try await store.put(
                id: entry.id, revision: 1, baseRevision: 0, blob: blob, dirty: true,
                contentHash: payload.contentHash(key: key))
        }
    }

    private static func entry(
        _ id: UUID, daysAgo: Int, hour: Int, now: Date, title: String, body: String
    ) -> Entry {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let today = EntryDay.date(from: EntryDay.journalDay(for: now)) ?? now
        let noon = calendar.date(byAdding: .day, value: -daysAgo, to: today) ?? today
        let written = calendar.date(bySettingHour: hour, minute: 10, second: 0, of: noon) ?? noon
        return Entry(
            id: id, day: EntryDay.string(from: noon), timeZone: TimeZone.current.identifier, createdAt: written,
            updatedAt: written, title: title, body: body, source: "iphone")
    }
}
#endif
