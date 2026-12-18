import Foundation
import Testing

@testable import OpenJournalCore

@MainActor
struct JournalRepositoryTests {
    /// Like `withLab`, but the body stays on the main actor (the repository is main-actor bound).
    private func withMainLab(_ body: (Lab) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "JournalRepositoryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(Lab(root: root))
    }

    private func repo(_ lab: Lab, _ device: Device) -> JournalRepository {
        JournalRepository(store: device.store, engine: device.engine, key: lab.key)
    }

    private func draft(_ body: String, day: String = "2026-12-17", created: TimeInterval = 1_797_516_309) -> Entry {
        Entry(
            id: UUID(), day: day, timeZone: "Europe/London", createdAt: Date(timeIntervalSince1970: created),
            updatedAt: Date(timeIntervalSince1970: created), body: body)
    }

    @Test func newEntryAppearsSorted() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let old = try await r.save(draft("old", day: "2026-12-01"), original: nil)
            let early = try await r.save(draft("early", created: 1_797_500_000), original: nil)
            let late = try await r.save(draft("late", created: 1_797_510_000), original: nil)

            #expect(r.entries.map(\.id) == [late.id, early.id, old.id])
            #expect(await a.store.record(late.id) == LocalRecord(revision: 1, baseRevision: 0, dirty: true))
            #expect(r.unreadableCount == 0)
        }
    }

    @Test func unsyncedIDsTrackDirtyEntries() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let saved = try await r.save(draft("one"), original: nil)
            #expect(r.unsyncedIDs == [saved.id])

            let error = await r.sync()
            #expect(error == nil)
            #expect(r.unsyncedIDs.isEmpty)

            var next = saved
            next.body = "two"
            _ = try await r.save(next, original: saved)
            #expect(r.unsyncedIDs == [saved.id])
        }
    }

    @Test func closedRepositoryDoesNothing() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let saved = try await r.save(draft("one"), original: nil)
            #expect(r.entries.count == 1)

            r.close()
            #expect(r.isClosed)
            #expect(r.entries.isEmpty)
            #expect(r.unsyncedIDs.isEmpty)
            try await r.load()
            #expect(r.entries.isEmpty)
            #expect(await r.sync() as? JournalRepositoryError == .closed)
            await #expect(throws: JournalRepositoryError.closed) {
                _ = try await r.save(saved, original: saved)
            }
            await #expect(throws: JournalRepositoryError.closed) { try await r.delete(saved) }
            #expect(r.entries.isEmpty)
            // The edit is still stored for the next unlock.
            #expect(await a.store.record(saved.id)?.revision == 1)
        }
    }

    @Test func twoEditsBeforeSyncPushLatest() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let first = try await r.save(draft("one"), original: nil)
            var next = first
            next.body = "two"
            let second = try await r.save(next, original: first)

            #expect(second.id == first.id)
            #expect(await a.store.record(first.id) == LocalRecord(revision: 2, baseRevision: 0, dirty: true))

            let error = await r.sync()
            #expect(error == nil)
            let server = try #require(await lab.server.current(first.id))
            #expect(server.revision == 1)
            let opened = try EntryCipher.open(server.blob, id: first.id, revision: 1, key: lab.key)
            #expect(opened == .entry(second))
            #expect(r.entries.count == 1)
            #expect(r.entries.allSatisfy { $0.conflictOf == nil })
            #expect(r.lastSync?.pushed == 1)
        }
    }

    @Test func deleteHidesEntry() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let e = try await r.save(draft("gone"), original: nil)
            _ = await r.sync()
            try await r.delete(e)

            #expect(r.entries.isEmpty)
            #expect(r.unreadableCount == 0)
            #expect(await a.store.record(e.id) == LocalRecord(revision: 2, baseRevision: 1, dirty: true))
            await #expect(throws: JournalRepositoryError.changedSinceShown) {
                try await r.delete(self.draft("never stored"))
            }
        }
    }

    @Test func staleDeleteIsRefused() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let r = repo(lab, a)
            let v1 = try await r.save(draft("v1"), original: nil)
            _ = await r.sync()
            _ = try await b.engine.sync(key: lab.key)
            try await lab.write(v1.id, "v2", on: b)
            _ = try await b.engine.sync(key: lab.key)
            #expect(await r.sync() == nil)
            let before = await a.store.record(v1.id)

            await #expect(throws: JournalRepositoryError.changedSinceShown) { try await r.delete(v1) }

            #expect(await a.store.record(v1.id) == before)
            #expect(r.entries.map(\.body) == ["v2"])
        }
    }

    @Test func replaceOnlyOverTheShownEntry() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let r = repo(lab, a)
            let v1 = try await r.save(draft("v1"), original: nil)
            var edited = v1
            edited.body = "v2"
            let v2 = try await r.save(edited, original: v1)

            // Back to v1 over v2: the same entry, a new revision, no copy.
            let back = try await r.replace(v2, with: v1)
            #expect(back.id == v1.id && back.conflictOf == nil && back.body == "v1")
            #expect(r.entries.map(\.body) == ["v1"])
            #expect(try await lab.text(v1.id, on: a) == "v1")
            #expect(await a.store.record(v1.id) == LocalRecord(revision: 3, baseRevision: 0, dirty: true))
            // Another id is refused.
            await #expect(throws: JournalRepositoryError.originalMismatch) {
                try await r.replace(back, with: self.draft("other"))
            }

            // B's edit is pulled: the stored entry is no longer the one shown. Refused, nothing changes, no copy.
            #expect(await r.sync() == nil)
            _ = try await b.engine.sync(key: lab.key)
            try await lab.write(v1.id, "from B", on: b)
            _ = try await b.engine.sync(key: lab.key)
            #expect(await r.sync() == nil)
            let before = await a.store.record(v1.id)
            await #expect(throws: JournalRepositoryError.changedSinceShown) { try await r.replace(back, with: v2) }
            #expect(await a.store.record(v1.id) == before)
            #expect(r.entries.map(\.body) == ["from B"])

            r.close()
            await #expect(throws: JournalRepositoryError.closed) { try await r.replace(back, with: v2) }
        }
    }

    @Test func syncShowsPulledEdit() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let r = repo(lab, a)
            try await lab.write(UUID(), "from B", on: b)
            _ = try await b.engine.sync(key: lab.key)
            #expect(r.entries.isEmpty)

            #expect(await r.sync() == nil)

            #expect(r.entries.map(\.body) == ["from B"])
        }
    }

    @Test func failedSyncStillReloads() async throws {
        try await withMainLab { lab in
            let a = try lab.device(api: FailingPutAPI(inner: lab.server))
            let b = try lab.device()
            let r = repo(lab, a)
            try await lab.write(UUID(), "from B", on: b)
            _ = try await b.engine.sync(key: lab.key)
            _ = try await r.save(draft("mine"), original: nil)

            // The pull applies B's entry, then the push fails.
            let error = await r.sync()

            #expect(error is URLError)
            #expect(Set(r.entries.map(\.body)) == ["from B", "mine"])
        }
    }

    @Test func staleEditorSavesCopy() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let r = repo(lab, a)
            let opened = try await r.save(draft("start"), original: nil)
            _ = await r.sync()
            _ = try await b.engine.sync(key: lab.key)

            // The editor is open on A; B edits and syncs; A pulls.
            try await lab.write(opened.id, "from B", on: b)
            _ = try await b.engine.sync(key: lab.key)
            _ = await r.sync()

            var edited = opened
            edited.body = "editor text"
            let saved = try await r.save(edited, original: opened)

            #expect(saved.id != opened.id)
            #expect(saved.conflictOf == opened.id)
            #expect(saved.body == "editor text")
            #expect(try await lab.text(opened.id, on: a) == "from B")
            #expect(try await lab.entry(saved.id, on: a)?.conflictOf == opened.id)
            #expect(await a.store.record(saved.id) == LocalRecord(revision: 1, baseRevision: 0, dirty: true))
            #expect(r.entries.count == 2)
        }
    }

    @Test func pushDuringEditIsNotAConflict() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let first = try await r.save(draft("one"), original: nil)
            var e = first
            e.body = "two"
            let second = try await r.save(e, original: first)

            // A sync pushes it, re-sealed at base + 1, while the editor is still open.
            #expect(await r.sync() == nil)
            #expect(await a.store.record(first.id) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))

            e.body = "three"
            let third = try await r.save(e, original: second)

            #expect(third.id == first.id)
            #expect(third.conflictOf == nil)
            #expect(r.entries.count == 1)
            #expect(r.entries.first?.body == "three")
            #expect(await a.store.record(first.id) == LocalRecord(revision: 2, baseRevision: 1, dirty: true))
        }
    }

    @Test func editOfUnreadableSavesCopy() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let opened = try await r.save(draft("readable"), original: nil)
            #expect(await r.sync() == nil)

            // The server gets a newer revision this app cannot open.
            let foreign = try EntryCipher.seal(
                .entry(makeEntry(opened.id, "other key")), id: opened.id, revision: 2, key: JournalKey.generate())
            _ = try await lab.server.putEntry(id: opened.id, revision: 2, blob: foreign)
            #expect(await r.sync() == nil)
            #expect(await a.store.record(opened.id)?.unreadableRevision == 2)

            var edited = opened
            edited.body = "my edit"
            let saved = try await r.save(edited, original: opened)

            #expect(saved.id != opened.id)
            #expect(saved.conflictOf == opened.id)
            #expect(try await lab.text(opened.id, on: a) == "readable")
            #expect(await a.store.record(opened.id)?.dirty == false)
            #expect(r.entries.contains { $0.id == saved.id && $0.body == "my edit" })
        }
    }

    @Test func unreadableRevisionIsReported() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let opened = try await r.save(draft("readable"), original: nil)
            let other = try await r.save(draft("other"), original: nil)
            #expect(await r.sync() == nil)
            #expect(await !r.hasUnreadableRevision(opened.id))

            // The server gets a revision this app cannot open: the entry still shows, and the mark is reported.
            let foreign = try EntryCipher.seal(
                .entry(makeEntry(opened.id, "other key")), id: opened.id, revision: 2, key: JournalKey.generate())
            _ = try await lab.server.putEntry(id: opened.id, revision: 2, blob: foreign)
            #expect(await r.sync() == nil)
            #expect(r.entries.contains { $0.id == opened.id })
            #expect(await r.hasUnreadableRevision(opened.id))
            #expect(await !r.hasUnreadableRevision(other.id))
            #expect(await !r.hasUnreadableRevision(UUID()))

            // The mark goes (the server no longer holds that revision): reported readable again.
            try await a.store.clearUnreadable(id: opened.id)
            #expect(await !r.hasUnreadableRevision(opened.id))
        }
    }

    @Test func loadSkipsUnreadable() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let good = try await r.save(draft("fine"), original: nil)
            let bad = UUID()
            let blob = try lab.sealNewerSchema(bad, "newer", revision: 1)
            try await a.store.put(id: bad, revision: 1, baseRevision: 1, blob: blob, dirty: false)

            try await r.load()

            #expect(r.entries.map(\.id) == [good.id])
            #expect(r.unreadableCount == 1)
        }
    }

    @Test func syncErrorIsReturned() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let e = try await r.save(draft("kept"), original: nil)
            let before = r.entries
            await lab.server.setOffline(true)

            let error = await r.sync()

            #expect(error is URLError)
            #expect(r.entries == before)
            #expect(r.lastSync == nil)
            #expect(await a.store.record(e.id) == LocalRecord(revision: 1, baseRevision: 0, dirty: true))
        }
    }

    @Test func saveRecordsContentHash() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let first = try await r.save(draft("one"), original: nil)
            var e = first
            e.body = "two"
            let second = try await r.save(e, original: first)

            let known = await a.store.knownContent(first.id)
            #expect(
                known == [
                    try EntryPayload.entry(first).contentHash(key: lab.key),
                    try EntryPayload.entry(second).contentHash(key: lab.key),
                ])

            try await r.delete(second)
            let withDelete = await a.store.knownContent(first.id)
            #expect(withDelete.count == 3)
        }
    }

    @Test func saveUpdatesEntriesInPlace() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            var saved: [Entry] = []
            for n in 0..<30 {
                let day = String(format: "2026-11-%02d", n % 28 + 1)
                let new = draft("entry \(n)", day: day, created: 1_797_000_000 + Double(n))
                saved.append(try await r.save(new, original: nil))
            }
            #expect(await r.sync() == nil)
            #expect(r.unsyncedIDs.isEmpty)
            let reads = await a.store.blobReadCount

            // An edit reads one blob: its own, to compare with the original. It moves to its new day.
            let shown = try #require(r.entries.first { $0.id == saved[5].id })
            var edited = shown
            edited.body = "edited"
            edited.day = "2026-12-31"
            let stored = try await r.save(edited, original: shown)
            #expect(await a.store.blobReadCount == reads + 1)
            #expect(r.entries.first == stored)
            // A new entry reads no blob; a delete reads only its own.
            let added = try await r.save(draft("new", day: "2026-11-15", created: 1_797_100_000), original: nil)
            #expect(await a.store.blobReadCount == reads + 1)
            try await r.delete(try #require(r.entries.first { $0.id == saved[0].id }))
            #expect(await a.store.blobReadCount == reads + 2)
            // A stale edit makes a copy; the original stays.
            let copy = try await r.save(edited, original: shown)
            #expect(copy.conflictOf == stored.id)
            #expect(await a.store.blobReadCount == reads + 3)

            // What is shown is what a full load reads.
            let entries = r.entries
            let unsynced = r.unsyncedIDs
            #expect(entries.count == 31)
            #expect(unsynced == [stored.id, added.id, saved[0].id, copy.id])
            try await r.load()
            #expect(r.entries == entries)
            #expect(r.unsyncedIDs == unsynced)
            #expect(r.unreadableCount == 0)
        }
    }

    @Test func staleLoadIsDropped() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let r = repo(lab, a)
            let first = try await r.save(draft("first"), original: nil)
            let fromB = UUID()
            try await lab.write(fromB, "from B", on: b)
            _ = try await b.engine.sync(key: lab.key)

            // An older load reads the store (only `first`), then waits before it shows what it read.
            let latch = Latch()
            r.afterLoadRead = { await latch.hold() }
            let older = Task { try await r.load() }
            #expect(await latch.waitUntilHeld())
            r.afterLoadRead = nil
            // Meanwhile A pulls B's entry and pushes its own, a newer load shows that, and a save follows.
            _ = try await a.engine.sync(key: lab.key)
            try await r.load()
            let second = try await r.save(draft("second", created: 1_797_516_400), original: nil)

            latch.release()
            try await older.value

            #expect(Set(r.entries.map(\.id)) == [first.id, fromB, second.id])
            #expect(r.unsyncedIDs == [second.id])
        }
    }

    @Test func loadKeepsSaveMadeDuringIt() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let r = repo(lab, a)
            let first = try await r.save(draft("first"), original: nil)
            let fromB = UUID()
            try await lab.write(fromB, "from B", on: b)
            _ = try await b.engine.sync(key: lab.key)
            _ = try await a.engine.sync(key: lab.key)

            // A load reads B's entry, then waits; a save lands before it shows what it read.
            let latch = Latch()
            r.afterLoadRead = { await latch.hold() }
            let load = Task { try await r.load() }
            #expect(await latch.waitUntilHeld())
            r.afterLoadRead = nil
            let second = try await r.save(draft("second", created: 1_797_516_400), original: nil)

            latch.release()
            try await load.value

            // The load shows B's entry, and the save stays.
            #expect(Set(r.entries.map(\.id)) == [first.id, fromB, second.id])
            #expect(r.unsyncedIDs == [second.id])
        }
    }

    @Test func saveOfExistingIdWithoutOriginalThrows() async throws {
        try await withMainLab { lab in
            let a = try lab.device()
            let r = repo(lab, a)
            let first = try await r.save(draft("one"), original: nil)
            await #expect(throws: JournalRepositoryError.entryAlreadyExists(first.id)) {
                try await r.save(first, original: nil)
            }
        }
    }
}

/// Pulls work; every push fails like a dropped connection.
private struct FailingPutAPI: JournalAPI {
    let inner: FakeJournalServer
    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        try await inner.allChanges(since: since, beforeNextPage: beforeNextPage)
    }
    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        try await inner.changePages(since: since, beforeNextPage: beforeNextPage)
    }
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        throw URLError(.notConnectedToInternet)
    }
}

/// Holds `hold()` callers until `release()`.
@MainActor
private final class Latch {
    private var held = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false

    func hold() async {
        held = true
        if released { return }
        await withCheckedContinuation { waiter = $0 }
    }

    /// Polls, so that a broken repository fails the test instead of hanging it.
    func waitUntilHeld() async -> Bool {
        for _ in 0..<500 where !held { try? await Task.sleep(for: .milliseconds(10)) }
        return held
    }

    func release() {
        released = true
        waiter?.resume()
        waiter = nil
    }
}
