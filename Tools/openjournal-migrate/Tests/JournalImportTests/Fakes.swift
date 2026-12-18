import Foundation
import JournalImport
import OpenJournalCore

/// Immich assets by id, for the check of "Show more from Immich" picks. `ImmichAsset` has no
/// public memberwise init, so each asset is decoded from the JSON Immich would send.
actor FakeLookup: AssetLookup {
    private let assets: [String: ImmichAsset]
    private let failure: (any Error)?
    /// The ids asked for, in order.
    private(set) var calls: [String] = []

    init(_ assets: [ImmichAsset] = [], failure: (any Error)? = nil) {
        self.assets = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.failure = failure
    }

    func asset(id: String) async throws -> ImmichAsset? {
        calls.append(id)
        if let failure { throw failure }
        return assets[id]
    }

    /// An asset as `GET /api/assets/{id}` returns it.
    static func asset(id: String, type: ImmichAssetType = .image, trashed: Bool = false) -> ImmichAsset {
        let json = """
            {"id": "\(id)", "type": "\(type.rawValue)", "localDateTime": "2026-03-02T15:00:00.000Z",
             "fileCreatedAt": "2026-03-02T18:00:00.000Z", "checksum": "AAAAAAAAAAAAAAAAAAAAAAAAAAA=",
             "isTrashed": \(trashed)}
            """
        return try! JSONDecoder().decode(ImmichAsset.self, from: Data(json.utf8))
    }
}
