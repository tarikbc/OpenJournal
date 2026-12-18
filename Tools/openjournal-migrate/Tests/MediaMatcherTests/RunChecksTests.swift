import AppleJournalExport
import Foundation
import Testing

@testable import MediaMatcher

@Suite struct RunChecksTests {
    @Test func summaryCountsRetryableItems() {
        let file = "Entries/2026-12-11.html"
        let assets = ["a", "b", "c", "d", "e"].map { id in
            ExportAsset(
                id: id, kind: .photo, file: "Resources/\(id).jpg",
                sidecar: id == "e" ? nil : Sidecar(date: Date(timeIntervalSince1970: 1_796_990_400)))
        }
        let export = ExportParseResult(
            root: URL(fileURLWithPath: "/export"),
            entries: [ExportEntry(sourceFile: file, day: "2026-12-11", title: nil, assets: assets)],
            issues: [ParseIssue(file: file, kind: .badSidecar)])
        let results = [
            MatchResult(entryFile: file, assetId: "a", status: .matched, immichAssetId: "X", method: .time),
            MatchResult(entryFile: file, assetId: "b", status: .review, candidates: ["Y"], note: "compare failed", retry: true),
            MatchResult(entryFile: file, assetId: "c", status: .unmatched, note: "candidates failed", retry: true),
            MatchResult(entryFile: file, assetId: "d", status: .unmatched, note: "probe failed: unreadable", retry: true),
            MatchResult(entryFile: file, assetId: "e", status: .review, candidates: ["W"], note: "thumbnail missing"),
            // Not in this export: left out of every count.
            MatchResult(entryFile: "Entries/gone.html", assetId: "z", status: .review, note: "compare failed", retry: true),
        ]
        let s = RunSummary(export: export, results: results, missingThumbnails: 2)
        #expect(s.results.count == 5)
        #expect(s.counts.total == 5 && s.counts.matched == 1 && s.counts.review == 2)
        // The structured flag counts, not the note text.
        #expect(s.retryable == 3)
        #expect(s.noThumbnail == 1)
        #expect(s.missingThumbnails == 2)
        #expect(s.undated == 1)
        #expect(s.parseIssues == 1)
        #expect(s.lines.contains("3 items failed temporarily; run the same command again to retry them."))
        #expect(s.lines.contains("1 items could not be compared: 2 Immich thumbnails are missing. A rerun cannot fix these."))

        let clean = RunSummary(export: export, results: [results[0]], missingThumbnails: 0)
        #expect(clean.lines.contains("0 items failed temporarily."))
        #expect(clean.lines.contains("0 Immich thumbnails are missing."))
        #expect(!clean.lines.contains { $0.contains("matched again") })
        let changed = RunSummary(export: export, results: [results[0]], missingThumbnails: 0, rescoredAll: true)
        #expect(changed.lines.first == "Matching rules or thresholds changed since the last run: every item was matched again.")
    }

    @Test func preflightRejectsNonImage() async {
        let noon = Date(timeIntervalSince1970: 1_796_990_400)
        let asset = FakeImmich.asset("I0", at: noon, localDay: "2026-12-11", width: 4, height: 3)
        func check(_ immich: FakeImmich) async -> String? {
            await Preflight.check(
                day: "2026-12-11", source: ImmichCandidateSource(client: immich.client),
                client: immich.client, session: immich.session)
        }
        // For example a sign-in page from a proxy in front of Immich.
        let page = FakeImmich(assets: [asset], thumbnails: ["I0": Data("<html>Sign in</html>".utf8)])
        #expect(await check(page) == "Immich did not return an image. Check the address and the key.")
        #expect(page.thumbnailRequests.count == 1)

        let good = FakeImmich(
            assets: [asset], thumbnails: ["I0": TestPictures.jpeg(seed: 0, width: 160, height: 120)])
        #expect(await check(good) == nil)
        // A day without assets has only the search to check.
        let empty = FakeImmich(assets: [], thumbnails: [:])
        #expect(await check(empty) == nil)
        #expect(empty.thumbnailRequests.isEmpty)
    }
}
