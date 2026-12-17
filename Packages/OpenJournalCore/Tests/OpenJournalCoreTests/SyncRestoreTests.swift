import Foundation
import Testing

@testable import OpenJournalCore

/// Restores and resets of the server (spec/FORMAT.md "Feed id"). The server goes back to an older snapshot and
/// gets a new feed id. The engine pulls everything again, pushes back what the restored server lacks or holds at a
/// lower revision, and does not push over an edit another device made on the restored version.
/// Uses the `Lab` helpers of SyncEngineTests.swift.
struct SyncRestoreTests {
    @Test func restoreRepushesNewerEntries() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let ids = (0..<4).map { _ in UUID() }
            for (n, id) in ids.enumerated() { try await lab.write(id, "entry \(n) v1", on: a) }
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)
            let snapshot = await lab.server.lastSeq
            let feedBefore = await lab.server.feedId

            // A edits two more times; B does not sync in between.
            try await lab.write(ids[0], "entry 0 v2", at: minute(1), on: a)
            _ = try await a.engine.sync(key: lab.key)
            try await lab.write(ids[0], "entry 0 v3", at: minute(2), on: a)
            try await lab.write(ids[1], "entry 1 v2", at: minute(2), on: a)
            _ = try await a.engine.sync(key: lab.key)
            #expect(await lab.server.current(ids[0])?.revision == 3)

            await lab.server.restore(toSeq: snapshot)
            #expect(await lab.server.current(ids[0])?.revision == 1)
            #expect(await lab.server.feedId != feedBefore)

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.restored)
            #expect(report.pulled == 0)
            #expect(report.pushed == 2)
            #expect(report.conflictCopies.isEmpty)
            #expect(report.rejected.isEmpty)
            #expect(await a.store.feedId == lab.server.feedId)
            // Pushed at the restored revision + 1 (the normal push rule).
            #expect(await lab.server.current(ids[0])?.revision == 2)
            #expect(await lab.server.current(ids[1])?.revision == 2)

            let bReport = try await b.engine.sync(key: lab.key)

            #expect(bReport.restored)
            #expect(bReport.pulled == 2)
            #expect(bReport.pushed == 0)
            #expect(bReport.conflictCopies.isEmpty)
            let expected = [
                ids[0]: "entry 0 v3", ids[1]: "entry 1 v2", ids[2]: "entry 2 v1", ids[3]: "entry 3 v1",
            ]
            for device in [a, b] {
                #expect(try await texts(on: device, lab) == expected)
            }
            #expect(try await serverTexts(lab) == expected)
        }
    }

    @Test func restoreKeepsEntriesServerNeverSaw() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let old = UUID()
            try await lab.write(old, "before the snapshot", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)
            let snapshot = await lab.server.lastSeq

            // After the snapshot: A adds two entries (one edited, so at revision 2), and B adds one.
            let fromA = UUID()
            let editedByA = UUID()
            try await lab.write(fromA, "A, after the snapshot", at: minute(1), on: a)
            try await lab.write(editedByA, "A, first text", at: minute(1), on: a)
            _ = try await a.engine.sync(key: lab.key)
            try await lab.write(editedByA, "A, second text", at: minute(2), on: a)
            _ = try await a.engine.sync(key: lab.key)
            let fromB = UUID()
            try await lab.write(fromB, "B, after the snapshot", at: minute(3), on: b)
            _ = try await b.engine.sync(key: lab.key)
            #expect(await b.store.record(editedByA)?.revision == 2)

            await lab.server.restore(toSeq: snapshot)
            #expect(await lab.server.current(fromA) == nil)
            #expect(await lab.server.current(fromB) == nil)

            let aReport = try await a.engine.sync(key: lab.key)

            // The restored server lacks both entries: A pushes them from revision 1 (base 0).
            #expect(aReport.restored)
            #expect(aReport.pushed == 2)
            #expect(await lab.server.current(fromA)?.revision == 1)
            #expect(await lab.server.current(editedByA)?.revision == 1)
            #expect(await a.store.record(editedByA) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))

            let bReport = try await b.engine.sync(key: lab.key)
            let aAgain = try await a.engine.sync(key: lab.key)

            // B held editedByA at revision 2; the server now has the same content at revision 1, so B adopts it.
            // B pushes back only its own entry.
            #expect(bReport.restored)
            #expect(bReport.pushed == 1)
            #expect(await b.store.record(editedByA) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
            #expect(await lab.server.current(editedByA)?.revision == 1)
            #expect(!aAgain.restored)
            #expect(aAgain.pulled == 1)
            for report in [aReport, bReport, aAgain] {
                #expect(report.conflictCopies.isEmpty)
                #expect(report.rejected.isEmpty)
            }
            let expected = [
                old: "before the snapshot", fromA: "A, after the snapshot", editedByA: "A, second text",
                fromB: "B, after the snapshot",
            ]
            for device in [a, b] {
                #expect(try await texts(on: device, lab) == expected)
            }
            #expect(try await serverTexts(lab) == expected)
        }
    }

    @Test func restoreThenOtherDeviceEditKeepsBoth() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let c = try lab.device()
            let x = UUID()  // on A: clean, at a higher revision than the restored server
            let y = UUID()  // on A: a local edit not pushed yet
            let z = UUID()  // deleted by C after the restore
            for id in [x, y, z] { try await lab.write(id, "v1", on: a) }
            _ = try await a.engine.sync(key: lab.key)
            _ = try await c.engine.sync(key: lab.key)
            let snapshot = await lab.server.lastSeq

            // Before the restore, A edits all three twice and pushes all but its last edit of y.
            for id in [x, y, z] { try await lab.write(id, "A v2", at: minute(1), on: a) }
            _ = try await a.engine.sync(key: lab.key)
            for id in [x, z] { try await lab.write(id, "A v3", at: minute(2), on: a) }
            _ = try await a.engine.sync(key: lab.key)
            try await lab.write(y, "A v3", at: minute(2), on: a)
            #expect(await a.store.record(x) == LocalRecord(revision: 3, baseRevision: 3, dirty: false))
            #expect(await a.store.record(y) == LocalRecord(revision: 3, baseRevision: 2, dirty: true))

            // The server goes back to revision 1 of all three. Then C edits x and y and deletes z, on revision 1.
            await lab.server.restore(toSeq: snapshot)
            try await lab.write(x, "C edit", at: minute(3), on: c)
            try await lab.write(y, "C edit", at: minute(3), on: c)
            try await lab.delete(z, at: minute(3), on: c)
            let cReport = try await c.engine.sync(key: lab.key)
            #expect(cReport.restored)
            #expect(cReport.pushed == 3)
            #expect(cReport.conflictCopies.isEmpty)
            var fromC: [UUID: Data] = [:]
            for id in [x, y, z] {
                let current = try #require(await lab.server.current(id))
                #expect(current.revision == 2)
                fromC[id] = current.blob
            }

            let report = try await a.engine.sync(key: lab.key)

            // A's versions are later than revision 1 but older than C's edits: they are not pushed over them.
            #expect(report.restored)
            #expect(report.conflictCopies.count == 3)
            #expect(report.pushed == 3)
            #expect(report.rejected.isEmpty)
            for id in [x, y, z] {
                #expect(await lab.server.current(id)?.revision == 2)
                #expect(await lab.server.current(id)?.blob == fromC[id])
            }

            _ = try await c.engine.sync(key: lab.key)

            for device in [a, c] {
                #expect(try await lab.text(x, on: device) == "C edit")
                #expect(try await lab.text(y, on: device) == "C edit")
                #expect(try await lab.payload(z, on: device) == .deleted(id: z, deletedAt: minute(3)))
                // A's texts live on as conflict copies.
                let copies = try await lab.entries(on: device).filter { $0.conflictOf != nil }
                #expect(copies.count == 3)
                #expect(Set(copies.compactMap(\.conflictOf)) == [x, y, z])
                #expect(copies.allSatisfy { $0.body == "A v3" })
            }
        }
    }

    @Test func offlineEditAfterRestoreKeepsOtherDeviceEdit() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let c = try lab.device()
            let x = UUID()  // C's edit is at A's base revision, with other bytes
            let y = UUID()  // C's edit is below A's base revision, and later than A's base version
            let z = UUID()  // nobody edits it after the restore: A's edit is pushed again, no copy
            for id in [x, y, z] { try await lab.write(id, "v1", on: a) }
            _ = try await a.engine.sync(key: lab.key)
            _ = try await c.engine.sync(key: lab.key)
            let snapshot = await lab.server.lastSeq

            // Before the restore, A pushes revision 2 of x, and revision 3 of y and z.
            for id in [x, y, z] { try await lab.write(id, "A v2", at: minute(1), on: a) }
            _ = try await a.engine.sync(key: lab.key)
            for id in [y, z] { try await lab.write(id, "A v3", at: minute(2), on: a) }
            _ = try await a.engine.sync(key: lab.key)

            // The server goes back to revision 1. C edits x and y on it and pushes revision 2.
            await lab.server.restore(toSeq: snapshot)
            try await lab.write(x, "C edit", at: minute(3), on: c)
            try await lab.write(y, "C edit", at: minute(3), on: c)
            let cReport = try await c.engine.sync(key: lab.key)
            #expect(cReport.pushed == 2)
            #expect(cReport.conflictCopies.isEmpty)
            #expect(await lab.server.current(x)?.revision == 2)
            #expect(await lab.server.current(y)?.revision == 2)

            // A is still offline and edits all three later than C did.
            for id in [x, y, z] { try await lab.write(id, "A offline", at: minute(5), on: a) }
            #expect(await a.store.record(x) == LocalRecord(revision: 3, baseRevision: 2, dirty: true))
            #expect(await a.store.record(y) == LocalRecord(revision: 4, baseRevision: 3, dirty: true))

            let report = try await a.engine.sync(key: lab.key)
            _ = try await c.engine.sync(key: lab.key)

            // C's edits stay on the server; A's offline texts of x and y become conflict copies.
            #expect(report.restored)
            #expect(report.conflictCopies.count == 2)
            #expect(report.pushed == 3)
            #expect(report.rejected.isEmpty)
            #expect(await lab.server.current(z)?.revision == 4)
            #expect(try await serverTexts(lab)[x] == "C edit")
            #expect(try await serverTexts(lab)[y] == "C edit")
            #expect(try await serverTexts(lab)[z] == "A offline")
            for device in [a, c] {
                #expect(try await lab.text(x, on: device) == "C edit")
                #expect(try await lab.text(y, on: device) == "C edit")
                #expect(try await lab.text(z, on: device) == "A offline")
                let copies = try await lab.entries(on: device).filter { $0.conflictOf != nil }
                #expect(copies.count == 2)
                #expect(Set(copies.compactMap(\.conflictOf)) == [x, y])
                #expect(copies.allSatisfy { $0.body == "A offline" })
            }
        }
    }

    @Test func offlineEditBeforeRestoreSurvives() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let c = try lab.device()
            let x = UUID()  // A holds a newer clean version
            let y = UUID()  // A also holds a pending edit
            let z = UUID()  // created after the snapshot, so the restored server lacks it
            for id in [x, y] { try await lab.write(id, "v1", on: a) }
            _ = try await a.engine.sync(key: lab.key)
            _ = try await c.engine.sync(key: lab.key)
            let snapshot = await lab.server.lastSeq
            try await lab.write(z, "v1", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await c.engine.sync(key: lab.key)

            // C edits all three offline and does not sync before the restore. A pushes two newer edits.
            for id in [x, y, z] { try await lab.write(id, "C offline", at: minute(1), on: c) }
            for id in [x, y, z] { try await lab.write(id, "A v2", at: minute(2), on: a) }
            _ = try await a.engine.sync(key: lab.key)
            for id in [x, y, z] { try await lab.write(id, "A v3", at: minute(3), on: a) }
            _ = try await a.engine.sync(key: lab.key)
            try await lab.write(y, "A v4 pending", at: minute(9), on: a)

            // The server goes back to the snapshot. C syncs first and pushes its offline edits.
            await lab.server.restore(toSeq: snapshot)
            let cReport = try await c.engine.sync(key: lab.key)
            #expect(cReport.restored)
            #expect(cReport.pushed == 3)
            #expect(cReport.conflictCopies.isEmpty)

            let report = try await a.engine.sync(key: lab.key)
            _ = try await c.engine.sync(key: lab.key)

            // A never held C's edits, so it does not push over them: it keeps both. C's texts stay under the
            // original ids; A's texts become conflict copies (older on the clock than A's, C's edits still win).
            #expect(report.restored)
            #expect(report.conflictCopies.count == 3)
            #expect(report.pushed == 3)
            #expect(report.rejected.isEmpty)
            let serverText = try await serverTexts(lab)
            for id in [x, y, z] { #expect(serverText[id] == "C offline") }
            for device in [a, c] {
                for id in [x, y, z] { #expect(try await lab.text(id, on: device) == "C offline") }
                let copies = try await lab.entries(on: device).compactMap { e in e.conflictOf.map { ($0, e.body) } }
                #expect(copies.count == 3)
                #expect(Dictionary(copies) { first, _ in first } == [x: "A v3", y: "A v4 pending", z: "A v3"])
            }
        }
    }

    @Test func firstSyncFeedChangedIsNotRestore() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            for _ in 0..<3 { try await lab.write(UUID(), "from A", on: a) }
            _ = try await a.engine.sync(key: lab.key)
            // B's first pull gets one page; then the server is restored (nothing lost) and the feed id changes.
            await lab.server.setPageSize(2)
            await lab.server.restore(toSeq: await lab.server.lastSeq, beforePage: 2)
            // As in firstSyncIsNotARestore, a clean entry the server lacks shows whether a restore pass ran.
            let clean = UUID()
            let blob = try EntryCipher.seal(.entry(makeEntry(clean, "clean")), id: clean, revision: 1, key: lab.key)
            try await b.store.put(id: clean, revision: 1, baseRevision: 1, blob: blob, dirty: false)

            let report = try await b.engine.sync(key: lab.key)

            // No feed id was stored, so there is nothing to recover: the pull simply starts again from 0.
            #expect(!report.restored)
            #expect(report.pulled == 3)
            #expect(report.pushed == 0)
            #expect(await b.store.record(clean) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
            #expect(await lab.server.current(clean) == nil)
            #expect(await b.store.feedId == lab.server.feedId)
        }
    }

    @Test func putFeedIdMismatchStopsPush() async throws {
        try await withLab { lab in
            let log = CallLog(lab.server)
            let a = try lab.device(api: log)
            // Pushed in id order: first, then second.
            let first = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
            let second = try #require(UUID(uuidString: "FFFFFFFF-0000-4000-8000-000000000001"))
            try await lab.write(first, "first", on: a)
            try await lab.write(second, "second", on: a)
            // The server is restored (nothing lost, a new feed id) while A's first put is on its way.
            let server = lab.server
            await server.setPutHook { id in
                guard id == first else { return }
                await server.restore(toSeq: await server.lastSeq)
            }

            let report = try await a.engine.sync(key: lab.key)

            // The put landed, but under another feed id than A's pull: A stops pushing and leaves the rest dirty.
            #expect(await log.puts == [PutCall(id: first, revision: 1, outcome: "ok")])
            #expect(report.pushed == 1)
            #expect(!report.restored)
            #expect(await a.store.record(first) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
            #expect(await a.store.record(second) == LocalRecord(revision: 1, baseRevision: 0, dirty: true))
            #expect(await lab.server.current(second) == nil)

            // The next sync runs the restore pass first, then pushes the rest.
            let next = try await a.engine.sync(key: lab.key)

            #expect(next.restored)
            #expect(next.pushed == 1)
            #expect(next.conflictCopies.isEmpty)
            #expect(await lab.server.current(second)?.revision == 1)
            #expect(await a.store.feedId == lab.server.feedId)
        }
    }

    @Test func feedChangedMidPullRestarts() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let log = CallLog(lab.server)
            let b = try lab.device(api: log)
            let shared = (0..<3).map { _ in UUID() }
            for (n, id) in shared.enumerated() { try await lab.write(id, "shared \(n)", on: a) }
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)
            let snapshot = await lab.server.lastSeq
            let fromB = UUID()
            try await lab.write(fromB, "B, after the snapshot", at: minute(1), on: b)
            _ = try await b.engine.sync(key: lab.key)
            _ = try await a.engine.sync(key: lab.key)
            let fromA = [UUID(), UUID()]
            try await lab.write(shared[0], "shared 0, edited by A", at: minute(2), on: a)
            for id in fromA { try await lab.write(id, "A, after the snapshot", at: minute(2), on: a) }
            _ = try await a.engine.sync(key: lab.key)
            // B's next pull gets one page of changes; then the server is restored and the feed id changes.
            await lab.server.setPageSize(2)
            await lab.server.restore(toSeq: snapshot, beforePage: 2)
            let callsBefore = await log.calls.count

            let report = try await b.engine.sync(key: lab.key)

            // The pull starts again from 0 in the same sync, and B pushes back the entry the server lost.
            #expect(Array(await log.calls.dropFirst(callsBefore)) == ["pull", "pull", "put"])
            #expect(report.restored)
            #expect(report.pulled == 0)
            #expect(report.pushed == 1)
            #expect(report.conflictCopies.isEmpty)
            #expect(await b.store.feedId == lab.server.feedId)
            #expect(await lab.server.current(fromB)?.revision == 1)

            let aReport = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)

            #expect(aReport.restored)
            #expect(aReport.pushed == 3)
            #expect(aReport.conflictCopies.isEmpty)
            var expected = [
                shared[0]: "shared 0, edited by A", shared[1]: "shared 1", shared[2]: "shared 2",
                fromB: "B, after the snapshot",
            ]
            for id in fromA { expected[id] = "A, after the snapshot" }
            for device in [a, b] {
                #expect(try await texts(on: device, lab) == expected)
            }
            #expect(try await serverTexts(lab) == expected)
        }
    }

    @Test func restoreRechecksUnreadableMarks() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let x = UUID()  // the restored server holds B's base again: the mark goes, B's edit is pushed
            let y = UUID()  // the restored server lacks it: the mark goes, B's edit is pushed from revision 1
            let w = UUID()  // the restored server still holds the unreadable revision: the mark stays
            let v = UUID()  // stored unreadable, and the restored server lacks it: pushed back as it is
            try await lab.write(x, "x v1", on: a)
            try await lab.write(w, "w v1", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)
            // A newer app version writes revisions this app cannot read.
            _ = try await lab.server.putEntry(id: w, revision: 2, blob: lab.sealNewerSchema(w, "newer", revision: 2))
            let snapshot = await lab.server.lastSeq
            try await lab.write(y, "y v1", on: a)
            _ = try await a.engine.sync(key: lab.key)
            #expect(try await b.engine.sync(key: lab.key).unreadable == [w])
            _ = try await lab.server.putEntry(id: x, revision: 2, blob: lab.sealNewerSchema(x, "newer", revision: 2))
            _ = try await lab.server.putEntry(id: y, revision: 2, blob: lab.sealNewerSchema(y, "newer", revision: 2))
            let unreadableV = try lab.sealNewerSchema(v, "newer", revision: 1)
            _ = try await lab.server.putEntry(id: v, revision: 1, blob: unreadableV)
            #expect(try await b.engine.sync(key: lab.key).unreadable == [x, y, v])
            try await lab.write(x, "B x edit", at: minute(1), on: b)
            try await lab.write(y, "B y edit", at: minute(1), on: b)
            // The marks hold B's edits back: they do not build on the server's revision 2.
            #expect(Set(try await b.engine.sync(key: lab.key).rejected) == [x, y])
            #expect(
                await b.store.record(x)
                    == LocalRecord(revision: 2, baseRevision: 1, dirty: true, unreadableRevision: 2))
            #expect(
                await b.store.record(v)
                    == LocalRecord(revision: 1, baseRevision: 1, dirty: false, unreadableRevision: 1))

            await lab.server.restore(toSeq: snapshot)

            let report = try await b.engine.sync(key: lab.key)

            #expect(report.restored)
            #expect(report.rejected.isEmpty)
            #expect(report.unreadable == [w])
            #expect(report.conflictCopies.isEmpty)
            #expect(report.pushed == 3)
            #expect(await b.store.record(x) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
            #expect(await b.store.record(y) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
            #expect(await b.store.record(v) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
            #expect(
                await b.store.record(w)
                    == LocalRecord(revision: 1, baseRevision: 1, dirty: false, unreadableRevision: 2))
            #expect(await lab.server.current(x)?.revision == 2)
            #expect(await lab.server.current(y)?.revision == 1)
            #expect(try await serverTexts(lab) == [x: "B x edit", y: "B y edit"])
            #expect(await lab.server.current(v)?.blob == unreadableV)
            #expect(await lab.server.current(w)?.revision == 2)
        }
    }

    @Test func firstSyncIsNotARestore() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            try await lab.write(UUID(), "from A", on: a)
            _ = try await a.engine.sync(key: lab.key)
            // B has no feed id yet. As a probe for a restore pass, it holds a clean entry the server lacks.
            let clean = UUID()
            let blob = try EntryCipher.seal(.entry(makeEntry(clean, "clean")), id: clean, revision: 1, key: lab.key)
            try await b.store.put(id: clean, revision: 1, baseRevision: 1, blob: blob, dirty: false)
            let mine = UUID()
            try await lab.write(mine, "new on B", on: b)
            #expect(await b.store.feedId == nil)

            let report = try await b.engine.sync(key: lab.key)

            #expect(!report.restored)
            #expect(report.pulled == 1)
            #expect(report.pushed == 1)
            #expect(await b.store.record(clean) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
            #expect(await lab.server.current(clean) == nil)
            #expect(await lab.server.current(mine)?.revision == 1)
            #expect(await b.store.feedId == lab.server.feedId)
            #expect(try await b.engine.sync(key: lab.key).restored == false)
        }
    }
}

// MARK: - Helpers

/// `n` minutes after the default `updatedAt` of `makeEntry`.
private func minute(_ n: Int) -> Date { defaultUpdatedAt.addingTimeInterval(Double(n) * 60) }

/// The body of every entry on the device that opens and is not deleted, by id.
private func texts(on device: Device, _ lab: Lab) async throws -> [UUID: String] {
    Dictionary(uniqueKeysWithValues: try await lab.entries(on: device).map { ($0.id, $0.body) })
}

/// The body of every entry on the server that opens and is not deleted, by id.
private func serverTexts(_ lab: Lab) async throws -> [UUID: String] {
    var result: [UUID: String] = [:]
    for change in try await lab.server.allChanges(since: 0).changes {
        let payload = try? EntryCipher.open(change.blob, id: change.id, revision: change.revision, key: lab.key)
        if case .entry(let entry)? = payload { result[change.id] = entry.body }
    }
    return result
}
