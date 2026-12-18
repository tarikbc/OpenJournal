import Foundation
import OpenJournalCore

/// Supplies the Immich assets of one calendar day (`yyyy-MM-dd`), the local day as Immich stores it.
/// The matcher asks once per distinct day for a whole run.
public protocol CandidateSource: Sendable {
    func assets(day: String) async throws -> [ImmichAsset]
}
