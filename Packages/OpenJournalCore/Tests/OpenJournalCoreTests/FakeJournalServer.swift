import Foundation
@testable import OpenJournalCore

/// An in-memory journal server with the wire rules of `server/internal/store/entries.go`:
/// one current row per id, a global seq, and a feed id that changes on restore.
actor FakeJournalServer: JournalAPI {
    private(set) var feedId = FakeJournalServer.newFeedId()
    var pageSize = 200

    private var rows: [UUID: Change] = [:]
    /// Every accepted put, in seq order. `restore(toSeq:)` rebuilds `rows` from it.
    private var history: [Change] = []
    private var offline = false
    private var failPage: Int?
    private var loseNext = false
    private var putHook: (@Sendable (UUID) async -> Void)?
    private var pendingRestore: (page: Int, toSeq: Int64)?

    func setPageSize(_ n: Int) { pageSize = n }
    func setOffline(_ on: Bool) { offline = on }
    func failOnPage(_ n: Int?) { failPage = n }
    func loseNextPutResponse() { loseNext = true }
    func setPutHook(_ hook: (@Sendable (UUID) async -> Void)?) { putHook = hook }

    /// Restores to `toSeq` just before page `page` of the next pull that gets that far is served (once),
    /// so the feed id changes between two pages of one pull.
    func restore(toSeq: Int64, beforePage page: Int) { pendingRestore = (page, toSeq) }

    /// The seq of the latest accepted put that is still in the history (0 for none).
    var lastSeq: Int64 { history.last?.seq ?? 0 }

    func current(_ id: UUID) -> (revision: UInt64, blob: Data)? {
        rows[id].map { ($0.revision, $0.blob) }
    }

    /// Models restoring an older snapshot: each id returns to its latest version with `seq <= toSeq`.
    func restore(toSeq: Int64) {
        history.removeAll { $0.seq > toSeq }
        rows = [:]
        for change in history { rows[change.id] = change }
        feedId = Self.newFeedId()
    }

    // MARK: JournalAPI

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        let feed = try await changePages(since: since, beforeNextPage: beforeNextPage)
        return (feed.pages.flatMap(\.changes), feed.pages.last?.cursor ?? since, feed.feedId)
    }

    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        var pages: [ChangesPage] = []
        var cursor = since
        var pageNumber = 0
        while true {
            pageNumber += 1
            if pageNumber > 1 { try await beforeNextPage() }
            if let pending = pendingRestore, pending.page == pageNumber {
                pendingRestore = nil
                restore(toSeq: pending.toSeq)
            }
            let page = try servePage(since: cursor, number: pageNumber)
            guard pages.first.map({ $0.feedId == page.feedId }) ?? true else { throw OpenJournalAPIError.feedChanged }
            pages.append(page)
            guard page.more else { return (pages, page.feedId) }
            guard page.cursor > cursor else { throw OpenJournalAPIError.invalidResponse }
            cursor = page.cursor
        }
    }

    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        if offline { throw URLError(.notConnectedToInternet) }
        guard blob.count <= OpenJournalLimits.maxEntryBlobBytes else { throw OpenJournalAPIError.tooLarge }
        if let existing = try check(id: id, revision: revision, blob: blob) {
            return existing
        }
        if let hook = putHook { await hook(id) }
        // The hook can suspend: check again, as the real server decides at write time.
        if let existing = try check(id: id, revision: revision, blob: blob) {
            return existing
        }
        let seq = (rows.values.map(\.seq).max() ?? 0) + 1
        let change = Change(id: id, revision: revision, seq: seq, blob: blob)
        rows[id] = change
        history.append(change)
        if loseNext {
            loseNext = false
            throw URLError(.timedOut)
        }
        return PutResult(seq: seq, feedId: feedId)
    }

    // MARK: Helpers

    /// Returns the stored result for an identical retry, throws on a conflict, or nil when the put is new.
    private func check(id: UUID, revision: UInt64, blob: Data) throws -> PutResult? {
        guard let current = rows[id] else { return nil }
        if revision == current.revision && blob == current.blob {
            return PutResult(seq: current.seq, feedId: feedId)
        }
        if revision <= current.revision { throw OpenJournalAPIError.conflict(currentRevision: current.revision) }
        return nil
    }

    private func servePage(since: Int64, number: Int) throws -> ChangesPage {
        if offline { throw URLError(.notConnectedToInternet) }
        if failPage == number { throw URLError(.networkConnectionLost) }
        let rest = rows.values.filter { $0.seq > since }.sorted { $0.seq < $1.seq }
        let page = Array(rest.prefix(pageSize))
        return ChangesPage(
            changes: page, cursor: page.last?.seq ?? since, more: rest.count > page.count, feedId: feedId)
    }

    private static func newFeedId() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}
