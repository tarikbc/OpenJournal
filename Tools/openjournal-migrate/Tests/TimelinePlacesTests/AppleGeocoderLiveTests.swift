import Foundation
import Testing

@testable import TimelinePlaces

/// Sends one public coordinate (Apple Park) to Apple. Runs only with `OJ_LIVE_GEOCODER` set:
/// `OJ_LIVE_GEOCODER=1 swift test --package-path Tools/openjournal-migrate --filter AppleGeocoderLiveTests`
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OJ_LIVE_GEOCODER"] != nil))
struct AppleGeocoderLiveTests {
    @Test func namesAPublicPlace() async throws {
        let applePark = GeoPosition(latitude: 37.3349, longitude: -122.0090)
        let found = try await AppleGeocoder().name(at: applePark)
        let name = try #require(found?.name)
        #expect(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}
