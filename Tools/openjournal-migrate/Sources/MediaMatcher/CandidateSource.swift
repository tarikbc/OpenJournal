import Foundation
import OpenJournalCore

/// Supplies the Immich assets of one calendar day (`yyyy-MM-dd`), the local day as Immich stores it.
/// The matcher asks once per distinct day for a whole run.
public protocol CandidateSource: Sendable {
    func assets(day: String) async throws -> [ImmichAsset]
}

/// Reads candidates from Immich, one day search per day, kept in memory for the run.
public actor ImmichCandidateSource: CandidateSource {
    private let client: ImmichClient
    private var days: [String: [ImmichAsset]] = [:]

    public init(client: ImmichClient) {
        self.client = client
    }

    public func assets(day: String) async throws -> [ImmichAsset] {
        if let cached = days[day] { return cached }
        let list = try await client.assets(on: DayWindow(day: day))
        days[day] = list
        return list
    }
}
