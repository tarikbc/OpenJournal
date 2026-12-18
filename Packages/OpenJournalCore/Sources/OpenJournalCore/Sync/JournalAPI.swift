import Foundation

/// The server calls the sync engine needs. `OpenJournalClient` is the real one; tests use an in-memory fake.
public protocol JournalAPI: Sendable {
    /// Follows the change feed to its end. Calls `beforeNextPage` before each page after the first; an error it throws
    /// stops the pull. Every conformer must call it between pages (one that returns a single page never needs to).
    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String)
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult
}

extension JournalAPI {
    public func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String) {
        try await allChanges(since: since, beforeNextPage: {})
    }
}

extension OpenJournalClient: JournalAPI {}
