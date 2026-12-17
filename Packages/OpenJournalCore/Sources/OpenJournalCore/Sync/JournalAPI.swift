import Foundation

/// The server calls the sync engine needs. `OpenJournalClient` is the real one; tests use an in-memory fake.
public protocol JournalAPI: Sendable {
    func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String)
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult
}

extension OpenJournalClient: JournalAPI {}
