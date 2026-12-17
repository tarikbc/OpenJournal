import Foundation
import Testing
@testable import OpenJournalCore

struct FakeJournalServerTests {
    private let a = UUID()
    private let b = UUID()

    @Test func revisionMustGrow() async throws {
        let s = FakeJournalServer()
        _ = try await s.putEntry(id: a, revision: 2, blob: Data([1]))
        await #expect(throws: OpenJournalAPIError.conflict(currentRevision: 2)) {
            _ = try await s.putEntry(id: a, revision: 1, blob: Data([2]))
        }
        await #expect(throws: OpenJournalAPIError.conflict(currentRevision: 2)) {
            _ = try await s.putEntry(id: a, revision: 2, blob: Data([9]))
        }
        let r = try await s.putEntry(id: a, revision: 3, blob: Data([3]))
        #expect(r.seq == 2)
    }

    @Test func identicalRetryIsIdempotent() async throws {
        let s = FakeJournalServer()
        let first = try await s.putEntry(id: a, revision: 1, blob: Data([1]))
        _ = try await s.putEntry(id: b, revision: 1, blob: Data([2]))
        let retry = try await s.putEntry(id: a, revision: 1, blob: Data([1]))
        #expect(retry == first)
        let all = try await s.allChanges(since: 0)
        #expect(all.changes.count == 2)
    }

    @Test func restoreChangesFeedId() async throws {
        let s = FakeJournalServer()
        _ = try await s.putEntry(id: a, revision: 1, blob: Data([1]))
        _ = try await s.putEntry(id: b, revision: 1, blob: Data([2]))
        let before = await s.feedId
        #expect(before.count == 32)
        await s.restore(toSeq: 1)
        let after = try await s.allChanges(since: 0)
        #expect(after.feedId != before)
        #expect(after.changes.map(\.id) == [a])
        let r = try await s.putEntry(id: b, revision: 1, blob: Data([2]))
        #expect(r.seq == 2)
    }

    @Test func restoreRollsBackAnEditedEntry() async throws {
        let s = FakeJournalServer()
        _ = try await s.putEntry(id: a, revision: 1, blob: Data([1]))  // seq 1
        _ = try await s.putEntry(id: b, revision: 1, blob: Data([2]))  // seq 2
        _ = try await s.putEntry(id: a, revision: 2, blob: Data([3]))  // seq 3
        await s.restore(toSeq: 2)
        let cur = await s.current(a)
        #expect(cur?.revision == 1)
        #expect(cur?.blob == Data([1]))
        let all = try await s.allChanges(since: 0)
        #expect(all.changes.map(\.seq) == [1, 2])
        // A device may re-push its newer revision after the restore.
        let r = try await s.putEntry(id: a, revision: 2, blob: Data([3]))
        #expect(r.seq == 3)
    }

    @Test func restoreBeforePageChangesFeedMidPull() async throws {
        let s = FakeJournalServer()
        await s.setPageSize(1)
        for i in 0..<3 { _ = try await s.putEntry(id: UUID(), revision: 1, blob: Data([UInt8(i)])) }
        await s.restore(toSeq: 1, beforePage: 2)
        await #expect(throws: OpenJournalAPIError.feedChanged) { _ = try await s.allChanges(since: 0) }
        // The restore happened once; the next pull sees the restored feed.
        let all = try await s.allChanges(since: 0)
        #expect(all.changes.map(\.seq) == [1])
        #expect(all.feedId == (await s.feedId))
        #expect(await s.lastSeq == 1)
    }

    @Test func offlineThrows() async throws {
        let s = FakeJournalServer()
        await s.setOffline(true)
        await #expect(throws: URLError.self) { _ = try await s.allChanges(since: 0) }
        await #expect(throws: URLError.self) { _ = try await s.putEntry(id: a, revision: 1, blob: Data()) }
        await s.setOffline(false)
        _ = try await s.putEntry(id: a, revision: 1, blob: Data())
    }

    @Test func pagingWalksAllPagesAndFailOnPage() async throws {
        let s = FakeJournalServer()
        await s.setPageSize(2)
        for i in 0..<5 { _ = try await s.putEntry(id: UUID(), revision: 1, blob: Data([UInt8(i)])) }
        let all = try await s.allChanges(since: 0)
        #expect(all.changes.map(\.seq) == [1, 2, 3, 4, 5])
        #expect(all.cursor == 5)
        let tail = try await s.allChanges(since: 5)
        #expect(tail.changes.isEmpty && tail.cursor == 5)
        await s.failOnPage(2)
        await #expect(throws: URLError.self) { _ = try await s.allChanges(since: 0) }
        await s.failOnPage(nil)
        _ = try await s.allChanges(since: 0)
    }

    @Test func loseNextPutResponseStoresThenThrows() async throws {
        let s = FakeJournalServer()
        await s.loseNextPutResponse()
        await #expect(throws: URLError.self) { _ = try await s.putEntry(id: a, revision: 1, blob: Data([1])) }
        #expect(await s.current(a)?.revision == 1)
        let retry = try await s.putEntry(id: a, revision: 1, blob: Data([1]))
        #expect(retry.seq == 1)
    }

    @Test func putHookRunsBeforeStoring() async throws {
        let s = FakeJournalServer()
        let seen = Seen()
        await s.setPutHook { id in await seen.add(id) }
        _ = try await s.putEntry(id: a, revision: 1, blob: Data([1]))
        #expect(await seen.ids == [a])
    }
}

private actor Seen {
    var ids: [UUID] = []
    func add(_ id: UUID) { ids.append(id) }
}
