import Foundation
import Testing

@testable import TimelinePlaces

/// Sends two public coordinates (Apple Park, and a point of the South Atlantic) to Apple. Runs
/// only with `OJ_LIVE_GEOCODER` set:
/// `OJ_LIVE_GEOCODER=1 swift test --package-path Tools/openjournal-migrate --filter AppleGeocoderLiveTests`
@Suite(.enabled(if: ProcessInfo.processInfo.environment["OJ_LIVE_GEOCODER"] != nil), .serialized)
struct AppleGeocoderLiveTests {
    @Test func namesAPublicPlace() async throws {
        let applePark = GeoPosition(latitude: 37.3349, longitude: -122.0090)
        let found = try await AppleGeocoder().name(at: applePark)
        let name = try #require(found?.name)
        #expect(!name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// Ruling P4: a point with no place (the South Atlantic, about 900 km from land) gives no name
    /// or an ocean name, never an error that would stop a commit run.
    @Test func aPointWithNoPlaceGivesNoError() async throws {
        let sea = GeoPosition(latitude: -30.0, longitude: -20.0)
        _ = try await AppleGeocoder().name(at: sea)
    }
}
