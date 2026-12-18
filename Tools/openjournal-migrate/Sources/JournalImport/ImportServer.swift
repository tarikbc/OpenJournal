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
    /// Looks up (read only) an asset that an upload got as a duplicate in the trash.
    func assetState(id: String) async throws -> ImmichAssetState
}

/// Where an Immich asset is, as a read-only lookup sees it.
public enum ImmichAssetState: Equatable, Sendable {
    /// In Immich and not in the trash (for example restored by the user).
    case live
    /// In the Immich trash.
    case inTrash
    /// Not found: purged from the trash, or never there.
    case gone
}

/// The result of one upload.
public enum UploadedMedia: Equatable, Sendable {
    /// Link this Immich id.
    case asset(String)
    /// A duplicate in the Immich trash (or not found right after the answer): not linked, not
    /// restored. The import records the id and reports the asset (`ReportReason.duplicateInTrash`).
    /// A rerun looks it up again instead of uploading: live → linked; still in the trash → reported
    /// again; gone (purged) → the file is uploaded again. When that upload gives the same id
    /// again, Immich keeps it where the key cannot read it (the Locked Folder): the import records
    /// it as hidden (`ImportState.hiddenDuplicates`) and never uploads it again.
    case inTrash(String)
}
