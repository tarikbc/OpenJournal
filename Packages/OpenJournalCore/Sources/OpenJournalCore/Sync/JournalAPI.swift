import Foundation

/// The server calls the sync engine needs. `OpenJournalClient` is the real one; tests use an in-memory fake.
public protocol JournalAPI: Sendable {
    func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String)
    /// The same feed as `allChanges(since:)`, as the pages the server sent, in order, all under `feedId`. Each page's
    /// `cursor` is where the next one starts; the last one's is the feed's cursor. The sync engine stores each page
    /// in one step. The default is one page made from `allChanges(since:)`: a wrapper that does not pass this call
    /// on still syncs, with the whole feed stored in one step.
    func changePages(since: Int64) async throws -> (pages: [ChangesPage], feedId: String)
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult
}

extension JournalAPI {
    public func changePages(since: Int64) async throws -> (pages: [ChangesPage], feedId: String) {
        let feed = try await allChanges(since: since)
        let page = ChangesPage(changes: feed.changes, cursor: feed.cursor, more: false, feedId: feed.feedId)
        return ([page], feed.feedId)
    }
}

extension OpenJournalClient: JournalAPI {}
