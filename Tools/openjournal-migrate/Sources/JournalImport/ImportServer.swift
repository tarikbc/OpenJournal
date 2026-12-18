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

/// Uploads an export media file to Immich (only with `--commit --upload-unmatched`). Its only
/// Immich write is the upload: it never restores, moves or deletes an asset.
public protocol MediaUploading: Sendable {
    /// Uploads the file. `.asset`: the new asset, or a live asset Immich already has with the same
    /// content (a duplicate). `.inTrash`: Immich answered with a duplicate that is in its trash, or
    /// that it does not find: it is not linked.
    func upload(file: URL, createdAt: Date) async throws -> UploadedMedia
    /// Looks up (read only) an asset that an upload got as a duplicate in the trash: true when it
    /// is in Immich and not in the trash (the user restored it).
    func isLive(assetId: String) async throws -> Bool
}

/// The result of one upload.
public enum UploadedMedia: Equatable, Sendable {
    /// Link this Immich id.
    case asset(String)
    /// A duplicate in the Immich trash (or gone): not linked, not restored. The import records the
    /// id and reports the asset (`ReportReason.duplicateInTrash`); a rerun looks it up again and
    /// links it once it is live. It never uploads the file again.
    case inTrash(String)
}
