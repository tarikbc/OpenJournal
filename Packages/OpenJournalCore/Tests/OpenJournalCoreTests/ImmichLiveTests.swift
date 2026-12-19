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
        // Immich 3 or 4: the API OpenJournal uses is the same in both.
        let major = try await c.serverVersion().split(separator: ".").first.flatMap { Int($0) }
        #expect(major.map { (3...4).contains($0) } == true)

        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        var first: ImmichAsset?
        for back in 1...30 where first == nil {
            let day = f.string(from: Date().addingTimeInterval(-Double(back) * 86400))
            first = try await c.assets(on: DayWindow(day: day)).first
        }
        guard let first else {
            Issue.record("no Immich assets in the last 30 days")
            return
        }
        let found = try await c.assets(withChecksums: [first.checksum])
        #expect(found[first.checksum]?.id == first.id)

        let (_, response) = try await URLSession.shared.data(for: c.thumbnailRequest(id: first.id, size: .thumbnail))
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("image/") == true)
    }
}
