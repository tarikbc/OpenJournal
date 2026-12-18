import Foundation

/// Compares an export file with an Immich asset. Lower means more similar.
public protocol PictureComparer: Sendable {
    func distance(exportFile: URL, immichAssetId: String) async throws -> Float
    /// A hint that these candidates are about to be compared, so their pictures can be
    /// fetched together. Errors are ignored here; `distance` reports them.
    func prepare(immichAssetIds: [String]) async
}

extension PictureComparer {
    public func prepare(immichAssetIds: [String]) async {}
}
