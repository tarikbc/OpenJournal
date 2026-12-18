import Foundation
import Testing

@testable import OpenJournalCore

/// Two or more `SyncEngine`s, each with its own `LocalStore` in a temp folder, against one
/// `FakeJournalServer`, simulate devices of one journal.
struct SyncEngineTests {
    // MARK: Brief tests

    @Test func pushesNewEntry() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let id = UUID()
            try await lab.write(id, "first", on: a)

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.pushed == 1)
            #expect(report.pulled == 0)
            #expect(report.conflictCopies.isEmpty)
            let server = try #require(await lab.server.current(id))
            #expect(server.revision == 1)
            #expect(server.blob == (try await a.store.blob(id)))
            #expect(await a.store.record(id) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
        }
    }

    @Test func pullsOtherDevicesEntry() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let id = UUID()
            try await lab.write(id, "from A", on: a)
            _ = try await a.engine.sync(key: lab.key)

            let report = try await b.engine.sync(key: lab.key)

            #expect(report.pulled == 1)
            #expect(report.pushed == 0)
            #expect(await b.store.record(id) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
            #expect(try await lab.text(id, on: b) == "from A")
            #expect(await b.store.cursor == 1)
            #expect(await b.store.feedId == lab.server.feedId)
        }
    }

    @Test func concurrentEditsKeepBoth() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let id = UUID()
            try await lab.write(id, "original", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)

            // Both edit offline; A syncs first.
            try await lab.write(id, "A's text", on: a)
            try await lab.write(id, "B's text", on: b)
            _ = try await a.engine.sync(key: lab.key)
            let report = try await b.engine.sync(key: lab.key)

            #expect(report.conflictCopies.count == 1)
            let copy = try #require(report.conflictCopies.first)
            #expect(report.pulled == 1)
            #expect(report.pushed == 1)
            #expect(Set(await b.store.ids()) == [id, copy])
            #expect(try await lab.text(id, on: b) == "A's text")
            #expect(await b.store.record(id) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
            let copied = try #require(try await lab.entry(copy, on: b))
            #expect(copied.body == "B's text")
            #expect(copied.conflictOf == id)
            #expect(await b.store.record(copy) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
            #expect(await lab.server.current(copy)?.revision == 1)

            _ = try await a.engine.sync(key: lab.key)
            #expect(Set(await a.store.ids()) == [id, copy])
            #expect(try await lab.text(id, on: a) == "A's text")
            #expect(try await lab.entry(copy, on: a)?.body == "B's text")
            #expect(try await lab.entry(copy, on: a)?.conflictOf == id)
        }
    }

    @Test func unopenableBlobKeepsLocal() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let x = UUID()
            try await lab.write(x, "readable", on: a)
            _ = try await a.engine.sync(key: lab.key)
            let before = try await a.store.blob(x)

            // The server gets a newer revision of x sealed with another key.
            let foreign = try EntryCipher.seal(
                .entry(makeEntry(x, "other key")), id: x, revision: 2, key: JournalKey.generate())
            _ = try await lab.server.putEntry(id: x, revision: 2, blob: foreign)
            // Other entries still sync both ways.
            let y = UUID()
            try await lab.write(y, "from B", on: b)
            _ = try await b.engine.sync(key: lab.key)
            let z = UUID()
            try await lab.write(z, "mine", on: a)

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.unreadable == [x])
            #expect(
                await a.store.record(x)
                    == LocalRecord(revision: 1, baseRevision: 1, dirty: false, unreadableRevision: 2))
            #expect(try await a.store.blob(x) == before)
            #expect(try await lab.text(x, on: a) == "readable")
            #expect(try await lab.text(y, on: a) == "from B")
            #expect(report.pulled == 1)
            #expect(report.pushed == 1)
            #expect(await lab.server.current(z)?.revision == 1)
            #expect(await lab.server.current(x)?.blob == foreign)
        }
    }

    @Test func olderRevisionIsIgnored() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let x = UUID()
            for text in ["v1", "v2", "v3"] {
                try await lab.write(x, text, on: a)
                _ = try await a.engine.sync(key: lab.key)
            }
            let v3 = try await a.store.blob(x)
            #expect(await lab.server.current(x)?.revision == 3)

            // The server goes back to revision 2; the pull starts again from 0 (Task 5 does this on a restore).
            await lab.server.restore(toSeq: 2)
            #expect(await lab.server.current(x)?.revision == 2)
            try await a.store.resetCursor()
            let seenDuringPush = Box<LocalRecord>()
            await lab.server.setPutHook { id in await seenDuringPush.set(await a.store.record(id)) }

            let report = try await a.engine.sync(key: lab.key)

            // Revision 2 was ignored and revision 3 was re-marked dirty, then pushed again.
            #expect(await seenDuringPush.value == LocalRecord(revision: 3, baseRevision: 2, dirty: true))
            #expect(report.pulled == 0)
            #expect(report.pushed == 1)
            #expect(report.conflictCopies.isEmpty)
            #expect(try await a.store.blob(x) == v3)
            #expect(try await lab.text(x, on: a) == "v3")
            #expect(await lab.server.current(x)?.revision == 3)
            #expect(await lab.server.current(x)?.blob == v3)
            #expect(await a.store.record(x) == LocalRecord(revision: 3, baseRevision: 3, dirty: false))
        }
    }

    @Test func deletionSyncs() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let x = UUID()
            try await lab.write(x, "to delete", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)
            #expect(try await lab.entries(on: b).map(\.id) == [x])

            try await lab.delete(x, on: a)
            _ = try await a.engine.sync(key: lab.key)
            let report = try await b.engine.sync(key: lab.key)

            #expect(report.pulled == 1)
            #expect(await b.store.record(x) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
            #expect(try await lab.payload(x, on: b) == .deleted(id: x, deletedAt: deletedAt))
            #expect(try await lab.entries(on: b).isEmpty)
            // The tombstone blob stays stored.
            #expect(try await b.store.blob(x) == (await lab.server.current(x)?.blob))
        }
    }

    @Test func offlineKeepsDirty() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let x = UUID()
            try await lab.write(x, "offline", on: a)
            await lab.server.setOffline(true)

            await #expect(throws: URLError.self) { try await a.engine.sync(key: lab.key) }
            #expect(await a.store.record(x) == LocalRecord(revision: 1, baseRevision: 0, dirty: true))
            #expect(await lab.server.current(x) == nil)

            await lab.server.setOffline(false)
            let report = try await a.engine.sync(key: lab.key)
            #expect(report.pushed == 1)
            #expect(await a.store.record(x) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
            #expect(await lab.server.current(x)?.revision == 1)
        }
    }

    @Test func failedPullKeepsCursor() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            try await lab.write(UUID(), "first", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)
            let mine = UUID()
            try await lab.write(mine, "mine", on: b)
            for i in 0..<5 { try await lab.write(UUID(), "new \(i)", on: a) }
            _ = try await a.engine.sync(key: lab.key)
            await lab.server.setPageSize(2)
            await lab.server.failOnPage(2)
            let cursorBefore = await b.store.cursor
            let recordsBefore = await records(of: b)
            #expect(cursorBefore == 1)

            await #expect(throws: URLError.self) { try await b.engine.sync(key: lab.key) }

            #expect(await b.store.cursor == cursorBefore)
            #expect(await records(of: b) == recordsBefore)
            #expect(await lab.server.current(mine) == nil)

            await lab.server.failOnPage(nil)
            let report = try await b.engine.sync(key: lab.key)
            #expect(report.pulled == 5)
            #expect(report.pushed == 1)
            #expect(await b.store.ids().count == 7)
            #expect(await b.store.cursor == 6)
        }
    }

    @Test func retryAfterLostResponse() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let x = UUID()
            try await lab.write(x, "once", on: a)
            await lab.server.loseNextPutResponse()

            await #expect(throws: URLError.self) { try await a.engine.sync(key: lab.key) }
            #expect(await lab.server.current(x)?.revision == 1)
            #expect(await a.store.record(x)?.dirty == true)

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.conflictCopies.isEmpty)
            #expect(report.pushed == 0)
            #expect(await a.store.record(x) == LocalRecord(revision: 1, baseRevision: 1, dirty: false))
            #expect(await a.store.ids() == [x])
            #expect(try await lab.text(x, on: a) == "once")
        }
    }

    @Test func staleBaseMakesConflict() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let x = UUID()
            try await lab.write(x, "v1", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)

            try await lab.write(x, "A edit 1", on: a)
            try await lab.write(x, "A edit 2", on: a)
            #expect(await a.store.record(x) == LocalRecord(revision: 3, baseRevision: 1, dirty: true))
            try await lab.write(x, "B edit", on: b)
            _ = try await b.engine.sync(key: lab.key)
            let bBlob = try #require(await lab.server.current(x)).blob

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.conflictCopies.count == 1)
            let copy = try #require(report.conflictCopies.first)
            // The server keeps B's revision 2; A's revision 3 did not overwrite it.
            #expect(await lab.server.current(x)?.revision == 2)
            #expect(await lab.server.current(x)?.blob == bBlob)
            #expect(try await lab.text(x, on: a) == "B edit")
            #expect(try await lab.entry(copy, on: a)?.body == "A edit 2")
            #expect(try await lab.entry(copy, on: a)?.conflictOf == x)
            #expect(await lab.server.current(copy)?.revision == 1)
        }
    }

    @Test func editDuringPushStaysDirty() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let x = UUID()
            try await lab.write(x, "first", on: a)
            // The hook runs while putEntry is suspended: a local save lands mid-push.
            await lab.server.setPutHook { _ in try? await lab.write(x, "second", on: a) }

            let report = try await a.engine.sync(key: lab.key)
            await lab.server.setPutHook(nil)

            #expect(report.pushed == 1)
            #expect(await lab.server.current(x)?.revision == 1)
            // Still dirty. It now builds on revision 1, which the server holds.
            #expect(await a.store.record(x) == LocalRecord(revision: 2, baseRevision: 1, dirty: true))
            #expect(try await lab.text(x, on: a) == "second")

            let next = try await a.engine.sync(key: lab.key)

            #expect(next.pushed == 1)
            #expect(next.conflictCopies.isEmpty)
            #expect(await lab.server.current(x)?.revision == 2)
            #expect(await lab.server.current(x)?.blob == (try await a.store.blob(x)))
            #expect(await a.store.record(x) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
            #expect(await a.store.ids() == [x])
        }
    }

    @Test func multiEditPushCannotOverwrite() async throws {
        try await withLab { lab in
            let log = CallLog(lab.server)
            let a = try lab.device(api: log)
            let b = try lab.device()
            let x = UUID()
            try await lab.write(x, "v1", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)
            try await lab.write(x, "A edit 1", on: a)
            try await lab.write(x, "A edit 2", on: a)
            #expect(await a.store.record(x) == LocalRecord(revision: 3, baseRevision: 1, dirty: true))
            try await lab.write(x, "B edit", on: b)
            // A's pull runs first; then B pushes its revision 2 just before A's put.
            await log.beforeFirstPut { _ = try? await b.engine.sync(key: lab.key) }
            let putsBefore = await log.puts.count

            let report = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)

            let puts = Array(await log.puts.dropFirst(putsBefore))
            // A pushed at base + 1 = 2, so the server refused it instead of taking revision 3.
            #expect(puts.first == PutCall(id: x, revision: 2, outcome: "conflict"))
            #expect(report.conflictCopies.count == 1)
            let copy = try #require(report.conflictCopies.first)
            #expect(report.rejected.isEmpty)
            #expect(await lab.server.current(x)?.revision == 2)
            #expect(await lab.server.current(x)?.blob == (try await b.store.blob(x)))
            for device in [a, b] {
                #expect(try await lab.text(x, on: device) == "B edit")
                #expect(try await lab.entry(copy, on: device)?.body == "A edit 2")
                #expect(try await lab.entry(copy, on: device)?.conflictOf == x)
            }
        }
    }

    @Test func editDuringResealedPushStaysDirty() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let x = UUID()
            try await lab.write(x, "v1", on: a)
            _ = try await a.engine.sync(key: lab.key)
            try await lab.write(x, "edit 1", on: a)
            try await lab.write(x, "edit 2", on: a)
            #expect(await a.store.record(x) == LocalRecord(revision: 3, baseRevision: 1, dirty: true))
            let seen = Box<LocalRecord>()
            let seenBlob = Box<Data>()
            await lab.server.setPutHook { id in
                // The re-sealed revision is stored before the put leaves; then a local save lands.
                await seen.set(await a.store.record(id))
                await seenBlob.set(try? await a.store.blob(id))
                try? await lab.write(x, "edit 3", on: a)
            }

            let report = try await a.engine.sync(key: lab.key)
            await lab.server.setPutHook(nil)

            #expect(report.pushed == 1)
            #expect(await seen.value == LocalRecord(revision: 2, baseRevision: 1, dirty: true))
            #expect(await lab.server.current(x)?.revision == 2)
            let resealed = try #require(await seenBlob.value)
            #expect(await lab.server.current(x)?.blob == resealed)
            #expect(try EntryCipher.open(resealed, id: x, revision: 2, key: lab.key) == .entry(makeEntry(x, "edit 2")))
            // Still dirty, now built on the pushed revision 2.
            #expect(await a.store.record(x) == LocalRecord(revision: 3, baseRevision: 2, dirty: true))

            let next = try await a.engine.sync(key: lab.key)

            #expect(next.pushed == 1)
            #expect(next.conflictCopies.isEmpty)
            #expect(await lab.server.current(x)?.revision == 3)
            #expect(await a.store.record(x) == LocalRecord(revision: 3, baseRevision: 3, dirty: false))
            #expect(try await lab.text(x, on: a) == "edit 3")
            #expect(await a.store.ids() == [x])
        }
    }

    @Test func resealedRetryAfterLostResponse() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let x = UUID()
            try await lab.write(x, "v1", on: a)
            _ = try await a.engine.sync(key: lab.key)
            try await lab.write(x, "edit 1", on: a)
            try await lab.write(x, "edit 2", on: a)
            await lab.server.loseNextPutResponse()

            await #expect(throws: URLError.self) { try await a.engine.sync(key: lab.key) }
            // The re-sealed revision 2 was stored locally, and the server holds the same bytes.
            #expect(await a.store.record(x) == LocalRecord(revision: 2, baseRevision: 1, dirty: true))
            #expect(await lab.server.current(x)?.blob == (try await a.store.blob(x)))

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.conflictCopies.isEmpty)
            #expect(report.pushed == 0)
            #expect(await a.store.record(x) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
            #expect(try await lab.text(x, on: a) == "edit 2")
            #expect(await a.store.ids() == [x])
        }
    }

    @Test func unopenableMultiEditIsNotPushed() async throws {
        try await withLab { lab in
            let log = CallLog(lab.server)
            let a = try lab.device(api: log)
            let x = UUID()
            // A twice-edited record (revision 3, base 1) this device can no longer open: it cannot be sealed
            // again at base + 1, and its own revision must not be sent.
            let lost = try EntryCipher.seal(
                .entry(makeEntry(x, "old key")), id: x, revision: 3, key: JournalKey.generate())
            try await a.store.put(id: x, revision: 3, baseRevision: 1, blob: lost, dirty: true)

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.rejected == [x])
            #expect(await log.puts.isEmpty)
            #expect(await a.store.record(x) == LocalRecord(revision: 3, baseRevision: 1, dirty: true))
            #expect(try await a.store.blob(x) == lost)
        }
    }

    // MARK: Controller decisions

    @Test func cancelledWaiterLeavesQueue() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let x = UUID()
            try await lab.write(x, "first", on: a)
            let entered = Gate()
            let release = Gate()
            await lab.server.setPutHook { _ in
                await entered.open()
                await release.wait()
            }
            let first = Task { try await a.engine.sync(key: lab.key) }
            guard await entered.wait(seconds: 5) else {
                await release.open()
                Issue.record("the first sync never reached putEntry")
                return
            }
            let second = Task { try await a.engine.sync(key: lab.key) }
            let third = Task { try await a.engine.sync(key: lab.key) }
            for _ in 0..<500 where await a.engine.queuedCount < 2 { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await a.engine.queuedCount == 2)

            second.cancel()
            for _ in 0..<500 where await a.engine.queuedCount > 1 { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await a.engine.queuedCount == 1)
            await #expect(throws: CancellationError.self) { _ = try await second.value }

            await release.open()
            #expect(try await first.value.pushed == 1)
            // The third caller still gets its turn.
            _ = try await third.value
            #expect(await a.engine.queuedCount == 0)
        }
    }

    @Test func cancelledSyncStopsBetweenSteps() async throws {
        try await withLab { lab in
            let entered = Gate()
            let release = Gate()
            let api = HoldPullAPI(lab.server, entered: entered, release: release)
            let a = try lab.device(api: api)
            let x = UUID()
            try await lab.write(x, "local", on: a)

            let task = Task { try await a.engine.sync(key: lab.key) }
            guard await entered.wait(seconds: 5) else {
                await release.open()
                Issue.record("the sync never reached the pull")
                return
            }
            task.cancel()
            await release.open()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
            // It stopped after the pull and sent nothing; the edit is still dirty.
            #expect(await lab.server.current(x) == nil)
            #expect(await a.store.record(x)?.dirty == true)
            // The next sync carries on.
            #expect(try await a.engine.sync(key: lab.key).pushed == 1)
        }
    }

    @Test func concurrentSyncsDoNotInterleave() async throws {
        try await withLab { lab in
            let log = CallLog(lab.server)
            let a = try lab.device(api: log)
            let x = UUID()
            try await lab.write(x, "first", on: a)
            let entered = Gate()
            let release = Gate()
            await lab.server.setPutHook { _ in
                await entered.open()
                await release.wait()
            }

            let first = Task { try await a.engine.sync(key: lab.key) }
            guard await entered.wait(seconds: 5) else {
                await release.open()
                Issue.record("the first sync never reached putEntry")
                return
            }
            // The first sync is suspended inside putEntry. A second sync now must wait for it.
            try await lab.write(x, "second", on: a)
            let second = Task { try await a.engine.sync(key: lab.key) }
            try await Task.sleep(for: .milliseconds(150))
            #expect(await log.calls == ["pull", "put"])
            await release.open()
            let firstReport = try await first.value
            let secondReport = try await second.value

            #expect(await log.maxInFlight == 1)
            #expect(await log.calls == ["pull", "put", "pull", "put"])
            #expect(firstReport.pushed == 1)
            #expect(secondReport.pushed == 1)
            #expect(secondReport.conflictCopies.isEmpty)
            #expect(await lab.server.current(x)?.revision == 2)
            #expect(await a.store.record(x) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
        }
    }

    @Test func unopenableNewEntryIsKept() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let y = UUID()
            let foreign = try EntryCipher.seal(
                .entry(makeEntry(y, "other key")), id: y, revision: 3, key: JournalKey.generate())
            _ = try await lab.server.putEntry(id: y, revision: 3, blob: foreign)

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.unreadable == [y])
            #expect(report.pulled == 0)
            #expect(report.pushed == 0)
            #expect(
                await a.store.record(y)
                    == LocalRecord(revision: 3, baseRevision: 3, dirty: false, unreadableRevision: 3))
            #expect(try await a.store.blob(y) == foreign)
            #expect(await a.store.cursor == 1)

            // Kept clean: it is never pushed back over the server's copy.
            let again = try await a.engine.sync(key: lab.key)
            #expect(again.pushed == 0)
            #expect(await lab.server.current(y)?.blob == foreign)
        }
    }

    @Test func storeFailureKeepsCursor() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            try await lab.write(UUID(), "one", on: b)
            try await lab.write(UUID(), "two", on: b)
            _ = try await b.engine.sync(key: lab.key)
            let entries = a.dir.appendingPathComponent("entries")
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: entries.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entries.path) }

            await #expect(throws: (any Error).self) { try await a.engine.sync(key: lab.key) }
            #expect(await a.store.cursor == 0)
            #expect(await a.store.ids().isEmpty)

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entries.path)
            let report = try await a.engine.sync(key: lab.key)
            #expect(report.pulled == 2)
            #expect(await a.store.cursor == 2)
        }
    }

    @Test func pullCommitsOncePerPage() async throws {
        try await withLab { lab in
            for n in 0..<500 {
                let id = UUID()
                let blob = try EntryCipher.seal(.entry(makeEntry(id, "entry \(n)")), id: id, revision: 1, key: lab.key)
                _ = try await lab.server.putEntry(id: id, revision: 1, blob: blob)
            }
            await lab.server.setPageSize(100)
            let a = try lab.device()
            let before = await a.store.generation

            let report = try await a.engine.sync(key: lab.key)

            // Five pages: five state writes, each with its page's changes and cursor.
            #expect(report.pulled == 500)
            #expect(await a.store.generation - before == 5)
            #expect(await a.store.ids().count == 500)
            #expect(await a.store.cursor == 500)
            #expect(await a.store.feedId == lab.server.feedId)
        }
    }

    @Test func pageErrorKeepsCommittedPages() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            for n in 0..<2 { try await lab.write(UUID(), "A \(n)", on: a) }
            _ = try await a.engine.sync(key: lab.key)
            let y = UUID()
            try await lab.write(y, "from B", on: b)
            _ = try await b.engine.sync(key: lab.key)
            // A pulls again from 0 in pages of two: page 1 holds its own two entries (nothing to write but the
            // cursor), page 2 holds B's entry, which cannot be stored.
            try await a.store.resetCursor()
            await lab.server.setPageSize(2)
            let entries = a.dir.appendingPathComponent("entries")
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: entries.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entries.path) }

            await #expect(throws: (any Error).self) { try await a.engine.sync(key: lab.key) }

            // Page 1 and its cursor are stored; nothing of page 2.
            #expect(await a.store.cursor == 2)
            #expect(await a.store.record(y) == nil)

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: entries.path)
            let report = try await a.engine.sync(key: lab.key)
            #expect(report.pulled == 1)
            #expect(try await lab.text(y, on: a) == "from B")
            #expect(await a.store.cursor == 3)
        }
    }

    @Test func failoverForwardsPages() async throws {
        try await withLab { lab in
            for n in 0..<30 {
                let id = UUID()
                let blob = try EntryCipher.seal(.entry(makeEntry(id, "entry \(n)")), id: id, revision: 1, key: lab.key)
                _ = try await lab.server.putEntry(id: id, revision: 1, blob: blob)
            }
            await lab.server.setPageSize(10)
            let home = URL(string: "http://journal.local:8097")!
            let selector = EndpointSelector(
                away: URL(string: "https://journal.example.com")!, home: home, probe: { _ in true })
            let server = lab.server
            let a = try lab.device(api: FailoverJournalAPI(selector: selector) { _ in server })
            let before = await a.store.generation

            let report = try await a.engine.sync(key: lab.key)

            // Through the failover wrapper the engine still gets three pages: three commits, each with its page's
            // changes and cursor, all from the home address.
            #expect(report.pulled == 30)
            #expect(await a.store.generation - before == 3)
            #expect(await a.store.ids().count == 30)
            #expect(await a.store.cursor == 30)
            #expect(await a.store.feedId == lab.server.feedId)
            #expect(await selector.lastChoice == home)
        }
    }

    // MARK: Other rules

    @Test func sameRevisionDifferentBlobKeepsBoth() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let x = UUID()
            let mine = try EntryCipher.seal(.entry(makeEntry(x, "mine")), id: x, revision: 2, key: lab.key)
            let theirs = try EntryCipher.seal(.entry(makeEntry(x, "theirs")), id: x, revision: 2, key: lab.key)
            try await a.store.put(id: x, revision: 2, baseRevision: 2, blob: mine, dirty: false)
            _ = try await lab.server.putEntry(id: x, revision: 2, blob: theirs)

            let report = try await a.engine.sync(key: lab.key)

            let copy = try #require(report.conflictCopies.first)
            #expect(report.conflictCopies.count == 1)
            #expect(report.pulled == 1)
            #expect(report.pushed == 1)
            #expect(try await lab.text(x, on: a) == "theirs")
            #expect(await a.store.record(x) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
            #expect(try await lab.entry(copy, on: a)?.body == "mine")
            #expect(try await lab.entry(copy, on: a)?.conflictOf == x)
            #expect(await lab.server.current(x)?.blob == theirs)
        }
    }

    @Test func localDeletionLosesConflict() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let x = UUID()
            try await lab.write(x, "v1", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)
            try await lab.write(x, "edited", on: a)
            _ = try await a.engine.sync(key: lab.key)
            let edited = try #require(await lab.server.current(x)).blob
            try await lab.delete(x, on: b)

            let report = try await b.engine.sync(key: lab.key)

            // The deletion is dropped; the incoming edit wins; no copy is made.
            #expect(report.conflictCopies.isEmpty)
            #expect(report.pushed == 0)
            #expect(await b.store.ids() == [x])
            #expect(try await lab.text(x, on: b) == "edited")
            #expect(await b.store.record(x) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
            #expect(await lab.server.current(x)?.blob == edited)
        }
    }

    @Test func pushConflictMakesCopy() async throws {
        try await withLab { lab in
            let log = CallLog(lab.server)
            let a = try lab.device(api: log)
            let b = try lab.device()
            let x = UUID()
            try await lab.write(x, "v1", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)
            try await lab.write(x, "A edit", on: a)
            try await lab.write(x, "B edit", on: b)
            // B pushes after A's pull but before A's push, so only the server sees the conflict.
            await log.beforeFirstPut { _ = try? await b.engine.sync(key: lab.key) }
            let callsBefore = await log.calls.count

            let report = try await a.engine.sync(key: lab.key)

            #expect(Array(await log.calls.dropFirst(callsBefore)) == ["pull", "put", "pull", "put"])
            #expect(report.rejected.isEmpty)
            #expect(report.conflictCopies.count == 1)
            let copy = try #require(report.conflictCopies.first)
            #expect(report.pushed == 1)
            #expect(try await lab.text(x, on: a) == "B edit")
            #expect(await a.store.record(x) == LocalRecord(revision: 2, baseRevision: 2, dirty: false))
            #expect(try await lab.entry(copy, on: a)?.body == "A edit")
            #expect(try await lab.entry(copy, on: a)?.conflictOf == x)
            #expect(await lab.server.current(x)?.blob == (try await b.store.blob(x)))
            #expect(await lab.server.current(copy)?.revision == 1)
        }
    }

    @Test func secondConflictStaysDirty() async throws {
        try await withLab { lab in
            let log = CallLog(lab.server)
            let a = try lab.device(api: log)
            let x = UUID()
            try await lab.write(x, "v1", on: a)
            // The server refuses x with a conflict that the extra pull cannot explain.
            await log.refusePuts(of: x, with: .conflict(currentRevision: 9))

            let report = try await a.engine.sync(key: lab.key)

            #expect(await log.calls == ["pull", "put", "pull", "put"])
            #expect(report.rejected == [x])
            #expect(report.pushed == 0)
            #expect(report.conflictCopies.isEmpty)
            #expect(await a.store.record(x) == LocalRecord(revision: 1, baseRevision: 0, dirty: true))
            #expect(try await lab.text(x, on: a) == "v1")
        }
    }

    // MARK: Never overwrite a server version this app cannot read

    @Test func unopenableIncomingWithLocalEditKeepsBoth() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let x = UUID()
            try await lab.write(x, "v1", on: a)
            _ = try await a.engine.sync(key: lab.key)
            _ = try await b.engine.sync(key: lab.key)
            // A runs a newer app: its revision 2 has a payload schema that B cannot read.
            let newer = try lab.sealNewerSchema(x, "A edit", revision: 2)
            try await a.store.put(id: x, revision: 2, baseRevision: 1, blob: newer, dirty: true)
            _ = try await a.engine.sync(key: lab.key)
            #expect(await lab.server.current(x)?.blob == newer)
            // B edited twice offline: revision 3, base 1.
            try await lab.write(x, "B edit 1", on: b)
            try await lab.write(x, "B edit 2", on: b)
            #expect(await b.store.record(x) == LocalRecord(revision: 3, baseRevision: 1, dirty: true))

            let report = try await b.engine.sync(key: lab.key)
            _ = try await a.engine.sync(key: lab.key)

            #expect(report.unreadable == [x])
            #expect(report.conflictCopies.count == 1)
            let copy = try #require(report.conflictCopies.first)
            #expect(report.rejected.isEmpty)
            // The server still holds A's revision 2 under the original id.
            #expect(await lab.server.current(x)?.revision == 2)
            #expect(await lab.server.current(x)?.blob == newer)
            #expect(
                await b.store.record(x)
                    == LocalRecord(revision: 2, baseRevision: 2, dirty: false, unreadableRevision: 2))
            #expect(try await b.store.blob(x) == newer)
            // B's text lives on as a conflict copy, on both devices.
            #expect(try await lab.entry(copy, on: b)?.body == "B edit 2")
            #expect(try await lab.entry(copy, on: b)?.conflictOf == x)
            #expect(await lab.server.current(copy)?.revision == 1)
            #expect(try await lab.entry(copy, on: a)?.body == "B edit 2")
            #expect(try await a.store.blob(x) == newer)
        }
    }

    @Test func editOverUnreadableIsNotPushed() async throws {
        try await withLab { lab in
            let log = CallLog(lab.server)
            let b = try lab.device(api: log)
            let x = UUID()
            try await lab.write(x, "v1", on: b)
            _ = try await b.engine.sync(key: lab.key)
            let newer = try lab.sealNewerSchema(x, "newer app", revision: 2)
            _ = try await lab.server.putEntry(id: x, revision: 2, blob: newer)
            #expect(try await b.engine.sync(key: lab.key).unreadable == [x])
            #expect(
                await b.store.record(x)
                    == LocalRecord(revision: 1, baseRevision: 1, dirty: false, unreadableRevision: 2))
            try await lab.write(x, "B edit 1", on: b)
            try await lab.write(x, "B edit 2", on: b)
            #expect(
                await b.store.record(x)
                    == LocalRecord(revision: 3, baseRevision: 1, dirty: true, unreadableRevision: 2))
            let callsBefore = await log.calls.count

            let report = try await b.engine.sync(key: lab.key)

            #expect(Array(await log.calls.dropFirst(callsBefore)) == ["pull"])
            #expect(report.rejected == [x])
            #expect(report.pushed == 0)
            #expect(await lab.server.current(x)?.revision == 2)
            #expect(await lab.server.current(x)?.blob == newer)
            #expect(
                await b.store.record(x)
                    == LocalRecord(revision: 3, baseRevision: 1, dirty: true, unreadableRevision: 2))
            #expect(try await lab.text(x, on: b) == "B edit 2")
        }
    }

    @Test func unopenableSameRevisionKeepsBoth() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let x = UUID()
            let mine = try EntryCipher.seal(.entry(makeEntry(x, "mine")), id: x, revision: 2, key: lab.key)
            try await a.store.put(id: x, revision: 2, baseRevision: 2, blob: mine, dirty: false)
            let newer = try lab.sealNewerSchema(x, "newer app", revision: 2)
            _ = try await lab.server.putEntry(id: x, revision: 2, blob: newer)

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.unreadable == [x])
            let copy = try #require(report.conflictCopies.first)
            #expect(report.conflictCopies.count == 1)
            #expect(report.pushed == 1)
            #expect(
                await a.store.record(x)
                    == LocalRecord(revision: 2, baseRevision: 2, dirty: false, unreadableRevision: 2))
            #expect(try await a.store.blob(x) == newer)
            #expect(try await lab.entry(copy, on: a)?.body == "mine")
            #expect(try await lab.entry(copy, on: a)?.conflictOf == x)
            #expect(await lab.server.current(x)?.blob == newer)
        }
    }

    @Test func unopenableLocalIsKept() async throws {
        try await withLab { lab in
            let a = try lab.device()
            let b = try lab.device()
            let x = UUID()
            // A local edit this device can no longer open (for example, sealed with an older key).
            let lost = try EntryCipher.seal(
                .entry(makeEntry(x, "old key")), id: x, revision: 2, key: JournalKey.generate())
            try await a.store.put(id: x, revision: 2, baseRevision: 1, blob: lost, dirty: true)
            let theirs = try EntryCipher.seal(.entry(makeEntry(x, "theirs")), id: x, revision: 2, key: lab.key)
            _ = try await lab.server.putEntry(id: x, revision: 2, blob: theirs)
            let y = UUID()
            try await lab.write(y, "still syncs", on: b)
            _ = try await b.engine.sync(key: lab.key)

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.rejected == [x])
            #expect(report.conflictCopies.isEmpty)
            #expect(report.pushed == 0)
            #expect(report.pulled == 1)
            #expect(
                await a.store.record(x)
                    == LocalRecord(revision: 2, baseRevision: 1, dirty: true, unreadableRevision: 2))
            #expect(try await a.store.blob(x) == lost)
            #expect(await lab.server.current(x)?.blob == theirs)
            #expect(try await lab.text(y, on: a) == "still syncs")
            #expect(await a.store.cursor == 2)
        }
    }

    // MARK: Per-entry push errors

    @Test func tooLargeEntryDoesNotBlockOthers() async throws {
        try await withLab { lab in
            let log = CallLog(lab.server)
            let a = try lab.device(api: log)
            // Pushed in id order: big, odd, then small.
            let big = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
            let odd = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000002"))
            let small = try #require(UUID(uuidString: "FFFFFFFF-0000-4000-8000-000000000001"))
            try await lab.write(big, String(repeating: "a", count: OpenJournalLimits.maxEntryBlobBytes + 1), on: a)
            try await lab.write(odd, "refused", on: a)
            try await lab.write(small, "small", on: a)
            await log.refusePuts(of: odd, with: .badRequest)

            let report = try await a.engine.sync(key: lab.key)

            #expect(report.rejected == [big, odd])
            #expect(report.pushed == 1)
            #expect(await lab.server.current(small)?.revision == 1)
            #expect(await lab.server.current(big) == nil)
            #expect(await a.store.record(big)?.dirty == true)
            #expect(await a.store.record(odd)?.dirty == true)
            #expect(await a.store.record(small)?.dirty == false)
        }
    }

    @Test func authErrorStopsPush() async throws {
        try await withLab { lab in
            let log = CallLog(lab.server)
            let a = try lab.device(api: log)
            let first = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
            let second = try #require(UUID(uuidString: "FFFFFFFF-0000-4000-8000-000000000001"))
            try await lab.write(first, "first", on: a)
            try await lab.write(second, "second", on: a)
            await log.refusePuts(of: first, with: .unauthorized)

            await #expect(throws: OpenJournalAPIError.unauthorized) { try await a.engine.sync(key: lab.key) }

            #expect(await log.calls == ["pull", "put"])
            #expect(await lab.server.current(second) == nil)
            #expect(await a.store.record(first)?.dirty == true)
            #expect(await a.store.record(second)?.dirty == true)
        }
    }
}

// MARK: - Helpers

// Shared with SyncRestoreTests.

let deletedAt = Date(timeIntervalSince1970: 1_797_520_000.5)
let defaultUpdatedAt = Date(timeIntervalSince1970: 1_797_516_360.5)

func makeEntry(_ id: UUID, _ body: String, updatedAt: Date = defaultUpdatedAt) -> Entry {
    Entry(
        id: id, day: "2026-12-17", timeZone: "Europe/London",
        createdAt: Date(timeIntervalSince1970: 1_797_516_309.125),
        updatedAt: updatedAt, body: body)
}

struct Device: Sendable {
    let dir: URL
    let store: LocalStore
    let engine: SyncEngine
}

struct Lab: Sendable {
    let root: URL
    let server = FakeJournalServer()
    let key = JournalKey.generate()

    func device(api: (any JournalAPI)? = nil) throws -> Device {
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try LocalStore(directory: dir)
        return Device(dir: dir, store: store, engine: SyncEngine(api: api ?? server, store: store))
    }

    /// A local save with the local-edit revision rule (Task 6 implements it in `JournalRepository`):
    /// a new entry gets revision 1 and base 0; an edit or delete of an existing entry gets
    /// revision + 1 and base = dirty ? base : revision. The content hash is remembered with it.
    func save(_ payload: EntryPayload, id: UUID, on device: Device) async throws {
        let record = await device.store.record(id)
        let revision = (record?.revision ?? 0) + 1
        let base = record.map { $0.dirty ? $0.baseRevision : $0.revision } ?? 0
        let blob = try EntryCipher.seal(payload, id: id, revision: revision, key: key)
        try await device.store.put(
            id: id, revision: revision, baseRevision: base, blob: blob, dirty: true,
            contentHash: try payload.contentHash(key: key))
    }

    func write(_ id: UUID, _ body: String, at updatedAt: Date = defaultUpdatedAt, on device: Device) async throws {
        try await save(.entry(makeEntry(id, body, updatedAt: updatedAt)), id: id, on: device)
    }

    /// A blob as a newer app version would write it: sealed with this journal's key, but with a payload
    /// schema this app does not know, so `EntryCipher.open` fails here.
    func sealNewerSchema(_ id: UUID, _ body: String, revision: UInt64) throws -> Data {
        let current = String(decoding: try JournalJSON.encode(EntryPayload.entry(makeEntry(id, body))), as: UTF8.self)
        let newer = current.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2")
        let blob = try SealedBlob.seal(
            Data(newer.utf8), key: key.symmetricKey, keyVersion: key.keyVersion, kind: .entry,
            id: id.uuidString.lowercased(), revision: revision)
        #expect(newer != current)
        #expect(throws: EntryDecodingError.unsupportedSchemaVersion(2)) {
            try EntryCipher.open(blob, id: id, revision: revision, key: key)
        }
        return blob
    }

    func delete(_ id: UUID, at date: Date = deletedAt, on device: Device) async throws {
        try await save(.deleted(id: id, deletedAt: date), id: id, on: device)
    }

    func payload(_ id: UUID, on device: Device) async throws -> EntryPayload? {
        guard let record = await device.store.record(id), let blob = try await device.store.blob(id) else {
            return nil
        }
        return try EntryCipher.open(blob, id: id, revision: record.revision, key: key)
    }

    func entry(_ id: UUID, on device: Device) async throws -> Entry? {
        guard case .entry(let entry) = try await payload(id, on: device) else { return nil }
        return entry
    }

    func text(_ id: UUID, on device: Device) async throws -> String? {
        try await entry(id, on: device)?.body
    }

    /// Every stored entry that opens and is not deleted.
    func entries(on device: Device) async throws -> [Entry] {
        var result: [Entry] = []
        for id in await device.store.ids() {
            if let entry = try? await entry(id, on: device) { result.append(entry) }
        }
        return result
    }
}

func withLab(_ body: (Lab) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "SyncEngineTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try await body(Lab(root: root))
}

func records(of device: Device) async -> [UUID: LocalRecord] {
    var result: [UUID: LocalRecord] = [:]
    for id in await device.store.ids() { result[id] = await device.store.record(id) }
    return result
}

struct PutCall: Equatable, Sendable {
    let id: UUID
    let revision: UInt64
    /// "ok", "conflict" or "error".
    let outcome: String
}

/// Wraps the fake server and records every call; `maxInFlight > 1` means two calls overlapped.
actor CallLog: JournalAPI {
    private let inner: FakeJournalServer
    private(set) var calls: [String] = []
    /// Every put that reached this wrapper, with its revision and how it ended.
    private(set) var puts: [PutCall] = []
    private(set) var maxInFlight = 0
    private var inFlight = 0
    private var firstPutAction: (@Sendable () async -> Void)?
    private var refusals: [UUID: OpenJournalAPIError] = [:]

    init(_ inner: FakeJournalServer) { self.inner = inner }

    /// Runs `action` once, just before the next put reaches the server.
    func beforeFirstPut(_ action: @escaping @Sendable () async -> Void) { firstPutAction = action }

    /// Every put of `id` throws `error` without reaching the server.
    func refusePuts(of id: UUID, with error: OpenJournalAPIError) { refusals[id] = error }

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        begin("pull")
        defer { inFlight -= 1 }
        return try await inner.allChanges(since: since, beforeNextPage: beforeNextPage)
    }

    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        begin("pull")
        defer { inFlight -= 1 }
        return try await inner.changePages(since: since, beforeNextPage: beforeNextPage)
    }

    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        begin("put")
        defer { inFlight -= 1 }
        if let action = firstPutAction {
            firstPutAction = nil
            await action()
        }
        do {
            if let error = refusals[id] { throw error }
            let result = try await inner.putEntry(id: id, revision: revision, blob: blob)
            puts.append(PutCall(id: id, revision: revision, outcome: "ok"))
            return result
        } catch {
            var outcome = "error"
            if let apiError = error as? OpenJournalAPIError, case .conflict = apiError { outcome = "conflict" }
            puts.append(PutCall(id: id, revision: revision, outcome: outcome))
            throw error
        }
    }

    private func begin(_ call: String) {
        calls.append(call)
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
    }
}

/// Suspends callers of `wait()` until `open()`.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Polls instead of suspending, so a broken engine fails the test instead of hanging it.
    func wait(seconds: Int) async -> Bool {
        for _ in 0..<(seconds * 100) where !isOpen {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return isOpen
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

private actor Box<Value: Sendable> {
    private(set) var value: Value?
    func set(_ value: Value?) { self.value = value }
}

/// Holds the first pull until released; the wait does not react to cancellation.
private actor HoldPullAPI: JournalAPI {
    private let inner: FakeJournalServer
    private let entered: Gate
    private let release: Gate
    private var held = false

    init(_ inner: FakeJournalServer, entered: Gate, release: Gate) {
        self.inner = inner
        self.entered = entered
        self.release = release
    }

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        await holdFirstPull()
        return try await inner.allChanges(since: since, beforeNextPage: beforeNextPage)
    }

    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        await holdFirstPull()
        return try await inner.changePages(since: since, beforeNextPage: beforeNextPage)
    }

    private func holdFirstPull() async {
        if !held {
            held = true
            await entered.open()
            await release.wait()
        }
    }

    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        try await inner.putEntry(id: id, revision: revision, blob: blob)
    }
}
