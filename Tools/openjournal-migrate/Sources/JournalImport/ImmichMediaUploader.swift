import Foundation
import OpenJournalCore

/// Uploads export media to Immich with `ImmichClient.uploadAsset` (only with `--commit
/// --upload-unmatched`; the client carries the upload key, which needs `asset.upload` and
/// `asset.read`).
///
/// The file name Immich keeps is the export file's own name (a UUID and the extension). The
/// upload's form fields name no device and no app; its User-Agent is URLSession's default, which
/// names the tool (Immich does not store it). Immich answers a file it already has with the existing
/// asset's id (a duplicate), for example after an upload whose answer was lost: the entry then
/// links that asset, and Immich never gets a second copy.
///
/// Immich 3.4.3 and 4.0.0 also answer with a duplicate in their trash. So a duplicate is looked up (`GET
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
        return try await assetState(id: result.id) == .live ? .asset(result.id) : .inTrash(result.id)
    }

    /// `.gone` when Immich does not find the asset (404, or 400 for an id it does not accept). A key
    /// without `asset.read` throws `ImmichError.forbidden`.
    public func assetState(id: String) async throws -> ImmichAssetState {
        guard let asset = try await client.asset(id: id) else { return .gone }
        return asset.isTrashed ? .inTrash : .live
    }
}
