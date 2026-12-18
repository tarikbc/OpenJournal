import Foundation
import OpenJournalCore

/// Uploads export media to Immich with `ImmichClient.uploadAsset` (only with `--commit
/// --upload-unmatched`; the client carries the upload key, which needs `asset.upload` and
/// `asset.read`).
///
/// The file name Immich keeps is the export file's own name (a UUID and the extension). The
/// upload names no device and no app. Immich answers a file it already has with the existing
/// asset's id (a duplicate), for example after an upload whose answer was lost: the entry then
/// links that asset, and Immich never gets a second copy.
///
/// Immich 3.4.3 also answers with a duplicate in its trash. So a duplicate is looked up (`GET
/// /api/assets/{id}`, read only): one in the trash, or one Immich does not find, gives `.inTrash`
/// and is not linked. The uploader never restores it: its only write is the upload.
public struct ImmichMediaUploader: MediaUploading {
    private let client: ImmichClient

    public init(client: ImmichClient) {
        self.client = client
    }

    public func upload(file: URL, createdAt: Date) async throws -> UploadedMedia {
        let result = try await client.uploadAsset(file: file, filename: file.lastPathComponent, createdAt: createdAt)
        guard result.isDuplicate else { return .asset(result.id) }
        return try await isLive(assetId: result.id) ? .asset(result.id) : .inTrash(result.id)
    }

    /// False when the asset is in the trash or Immich does not find it (404, or 400 for an id it
    /// does not accept). A key without `asset.read` throws `ImmichError.forbidden`.
    public func isLive(assetId: String) async throws -> Bool {
        guard let asset = try await client.asset(id: assetId) else { return false }
        return !asset.isTrashed
    }
}
