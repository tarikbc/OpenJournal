import Foundation

/// Compares an export file with an Immich asset. Lower means more similar.
public protocol PictureComparer: Sendable {
    func distance(exportFile: URL, immichAssetId: String) async throws -> Float
}
