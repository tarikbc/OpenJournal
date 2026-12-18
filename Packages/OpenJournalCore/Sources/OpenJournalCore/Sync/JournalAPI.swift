import Foundation

/// The server calls the sync engine needs. `OpenJournalClient` is the real one; tests use an in-memory fake.
public protocol JournalAPI: Sendable {
    /// Follows the change feed to its end. Calls `beforeNextPage` before each page after the first; an error it throws
    /// stops the pull. Every conformer must call it between pages (one that returns a single page never needs to).
    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String)
    /// The same feed as `allChanges(since:beforeNextPage:)`, as the pages the server sent, in order, all under
    /// `feedId`. Each page's `cursor` is where the next one starts; the last one's is the feed's cursor. The sync
    /// engine stores each page in one step. The same hook rule as `allChanges`: calls `beforeNextPage` before each
    /// page after the first, and an error it throws stops the pull. Every conformer must call it between pages (one
    /// that returns a single page never needs to).
    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult
}

extension JournalAPI {
    public func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String) {
        try await allChanges(since: since, beforeNextPage: {})
    }

    /// `changePages(since:beforeNextPage:)` with no hook of the caller's. It is not a requirement, so a call through
    /// `any JournalAPI` always reaches the conformer's paged call (and a wrapper's own check between pages).
    public func changePages(since: Int64) async throws -> (pages: [ChangesPage], feedId: String) {
        try await changePages(since: since, beforeNextPage: {})
    }
}

extension OpenJournalClient: JournalAPI {}
