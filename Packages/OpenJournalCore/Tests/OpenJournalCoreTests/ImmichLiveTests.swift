import Foundation
import Testing

@testable import OpenJournalCore

private let liveURL = ProcessInfo.processInfo.environment["IMMICH_URL"].flatMap { URL(string: $0) }
private let liveKey = ProcessInfo.processInfo.environment["IMMICH_API_KEY"]

/// Runs against a real Immich server. Never logs the key.
@Suite(.enabled(if: liveURL != nil && liveKey != nil)) struct ImmichLiveTests {
    private func client() -> ImmichClient { ImmichClient(baseURL: liveURL!, apiKey: liveKey!) }

    @Test func liveRoundTrip() async throws {
        let c = client()
        #expect(try await c.serverVersion().hasPrefix("3."))

        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        let yesterday = f.string(from: Date().addingTimeInterval(-86400))
        let assets = try await c.assets(on: DayWindow(day: yesterday))

        guard let first = assets.first else { return }
        let found = try await c.assets(withChecksums: [first.checksum])
        #expect(found[first.checksum]?.id == first.id)

        let (_, response) = try await URLSession.shared.data(for: c.thumbnailRequest(id: first.id, size: .thumbnail))
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("image/") == true)
    }
}
