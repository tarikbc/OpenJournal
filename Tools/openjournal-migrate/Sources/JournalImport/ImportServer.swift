import Foundation
import OpenJournalCore

/// The OpenJournal server calls the import makes. `OpenJournalClient` is the real one; tests use
/// a fake. Only these calls exist on every Core branch the import builds with.
public protocol ImportServer: Sendable {
    func pair(code: String, deviceName: String) async throws -> PairResult
    /// Nil when the server has no keyring yet (the journal is not set up).
    func keyring() async throws -> Keyring?
    /// The whole change feed from `since`: the latest version of each entry.
    func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String)
    /// Throws `OpenJournalAPIError.conflict` when `revision` is not above the stored one.
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult
    /// Create-once: throws `OpenJournalAPIError.exists` when the id is stored.
    func putAttachment(id: UUID, data: Data) async throws
    /// The stored sealed attachment. The import reads one only after `exists`, to check that the
    /// stored attachment is the file it would store.
    func attachment(id: UUID) async throws -> Data
}

extension OpenJournalClient: ImportServer {}

/// Uploads an export media file to Immich (only with `--commit --upload-unmatched`).
public protocol MediaUploading: Sendable {
    /// Returns the Immich asset id: of the new asset, or of the asset Immich already has with the
    /// same content (a duplicate).
    func upload(file: URL, createdAt: Date) async throws -> String
}
