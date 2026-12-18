import Foundation
import Testing
import TimelinePlaces

/// The places command's documentation states its rules: these phrases are checked word for word.
/// The files are read from the source tree (`#filePath`).
@Suite struct PlacesReadmeTests {
    /// `Tools/openjournal-migrate`.
    private static let tool = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func text(_ url: URL) throws -> String {
        // Joined lines: a phrase may wrap.
        try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ")
    }

    /// The README's `## Places from Google location history` section, up to the next `## ` heading.
    private static func places() throws -> String {
        let readme = try text(tool.appendingPathComponent("README.md"))
        let start = try #require(readme.range(of: "## Places from Google location history "))
        let rest = readme[start.upperBound...]
        return String(rest[..<(rest.range(of: " ## ")?.lowerBound ?? rest.endIndex)])
    }

    @Test func placesSectionStatesTheRules() throws {
        let places = try Self.places()
        for phrase in [
            "05:00 to 05:00", "at least 20 minutes", "probability of 0.5 or more",
            "Only entries without places change, and only their places.", "at most 5 places", "within 150 m",
            "at most 1 request a second", "The tool never changes, moves or deletes the Timeline files.",
            "security delete-generic-password -s \"OpenJournal places device\"", "Export Timeline data",
        ] {
            #expect(places.contains(phrase), "\(phrase)")
        }
        for part in [
            "### Export the Timeline from Google Maps", "### The procedure", "### What it changes", "### Safety",
            "### Reruns and conflict copies", "### Exit codes",
        ] {
            #expect(places.contains(part), "\(part)")
        }
    }

    @Test func cleanUpMatchesTheRunner() throws {
        let places = try Self.places()
        let delete = try #require(PlacesRunner.cleanUp.range(of: "security delete-generic-password"))
        let command = String(PlacesRunner.cleanUp[delete.lowerBound...])
        #expect(command == "security delete-generic-password -s \"\(PlacesRunner.deviceService)\"")
        #expect(places.contains(command))
        #expect(places.contains("openjournal revoke <id>"))
        #expect(places.contains("\"\(PlacesRunner.deviceName)\""))
        // Clean up only after a commit that ended well; after an error or a restore, rerun.
        #expect(places.contains("Only after a commit run that ends with that line, clean up"))
        #expect(places.contains("After an error or a restore, the device and the token stay for the rerun"))
        #expect(!places.contains("also ends with the cleanup line"))
    }

    /// `AppleGeocoder` uses MapKit's macOS 26 API, which only the macOS 26 SDK (Xcode 26) has.
    @Test func requirementsNameTheXcodeThatBuildsTheTool() throws {
        let readme = try Self.text(Self.tool.appendingPathComponent("README.md"))
        #expect(readme.contains("Requirements: macOS 15 or later, and Xcode 26 or later (Swift 6.2)."))
        #expect(!readme.contains("Xcode 16 or later"))
    }

    @Test func lastLinesMatchTheRunner() throws {
        let places = try Self.places()
        // Both runs need the pairing; only the first run pairs.
        #expect(places.contains("both need this Mac paired with the server (the first run pairs it)"))
        #expect(!places.contains("so both pair this Mac"))
        // The export's file name can differ.
        #expect(places.contains("(for example `location-history.json`; the name can differ)"))
        // A push that stops: its two lines, as the runner says them.
        #expect(PlacesRunner.leftLine(3).hasPrefix("3 entries did not get their places"))
        #expect(PlacesMessages.message(for: PlacesRunError.notAllSent(3)).hasPrefix("The push stopped: "))
        #expect(places.contains("\"N entries did not get their places\" and \"The push stopped: …\""))
        // After a restore, the last line is `rerunOrCleanUp`; the line before it says to run again.
        #expect(PlacesRunner.restoredDuringRun.hasSuffix("then run the same command again."))
        #expect(PlacesRunner.rerunOrCleanUp.hasPrefix("The device token stays in the Keychain"))
        #expect(places.contains("(\"… then run the same command again\"), and its last line is \"The device token stays in the Keychain … for a rerun.\""))
        #expect(!places.contains("its last line is the same"))
    }

    @Test func formatNotesPlacesFromTimeline() throws {
        let format = try Self.text(
            Self.tool.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("spec/FORMAT.md"))
        #expect(
            format.contains(
                "`openjournal-migrate places` adds `Place`s with `source` `migration` (no new value) to entries that have no places. It changes only `places`, and `updatedAt` as any edit does; `createdAt`, `day`, `source`, title, body and media stay the same."
            ))
    }
}
