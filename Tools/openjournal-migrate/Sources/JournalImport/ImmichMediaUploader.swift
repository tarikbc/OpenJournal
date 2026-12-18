import Foundation
import OpenJournalCore

/// Uploads export media to Immich with `ImmichClient.uploadAsset` (only with `--commit
/// --upload-unmatched`; the client carries the upload key).
///
/// The file name Immich keeps is the export file's own name (a UUID and the extension). The
/// upload names no device and no app. Immich answers a file it already has with the existing
/// asset's id (a duplicate), for example after an upload whose answer was lost: the entry then
/// links that asset, and Immich never gets a second copy.
public struct ImmichMediaUploader: MediaUploading {
    private let client: ImmichClient

    public init(client: ImmichClient) {
        self.client = client
    }

    public func upload(file: URL, createdAt: Date) async throws -> String {
        try await client.uploadAsset(file: file, filename: file.lastPathComponent, createdAt: createdAt).id
    }
}
