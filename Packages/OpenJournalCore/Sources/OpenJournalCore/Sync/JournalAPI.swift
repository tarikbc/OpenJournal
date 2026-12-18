import Foundation

/// The server calls the sync engine needs. `OpenJournalClient` is the real one; tests use an in-memory fake.
public protocol JournalAPI: Sendable {
    func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String)
    /// `allChanges(since:)` that calls `beforeNextPage` before each page after the first. An error it throws stops
    /// the pull. An API that returns one page never calls it.
    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult
}

extension JournalAPI {
    public func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        try await allChanges(since: since)
    }
}

extension OpenJournalClient: JournalAPI {}
