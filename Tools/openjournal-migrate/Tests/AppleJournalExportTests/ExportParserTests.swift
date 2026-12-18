import Foundation
import Testing

@testable import AppleJournalExport

private func fixtureExport() throws -> URL {
    let url = try #require(Bundle.module.url(forResource: "Fixtures/Export", withExtension: nil))
    return url
}

private func entry(_ file: String) throws -> ExportEntry {
    let all = try ExportParser.parse(folder: fixtureExport())
    return try #require(all.first { $0.sourceFile.hasSuffix(file) })
}

private func parseHTML(_ body: String, file: String = "2024-01-01.html") throws -> ExportEntry {
    let html = "<!DOCTYPE html><html><head></head><body>\(body)</body></html>"
    return try ExportParser.parseEntry(
        html: Data(html.utf8), fileName: file, sourceFile: "Entries/\(file)", exportFolder: nil)
}

@Suite struct ExportParserTests {
    @Test func parsesEntryDayAndTitle() throws {
        let e = try entry("2026-05-14_Evening_walk.html")
        #expect(e.day == "2026-05-14")
        #expect(e.title == "Evening walk")
        #expect(e.sourceFile == "Entries/2026-05-14_Evening_walk.html")
    }

    @Test func untitledPortugueseWeekday() throws {
        let e = try entry("2026-12-16_Quarta.html")
        #expect(e.day == "2026-12-16")
        #expect(e.title == nil)
    }

    @Test func parsesAssetsInOrder() throws {
        let e = try entry("2026-05-14_Evening_walk.html")
        #expect(e.assets.map(\.kind) == [.video, .livePhoto, .multiPinMap])
        #expect(
            e.assets.map(\.file) == [
                "Resources/VIDEO-FILE-0001.mov", "Resources/LIVE-0002.heic",
                "Resources/MAP-0003.png",
            ])
        #expect(e.assets[0].id == "GRID-VIDEO-0001")
        #expect(e.assets[0].kind.isMatchable)
        #expect(!e.assets[2].kind.isMatchable)
    }

    @Test func readsSidecarDate() throws {
        let e = try entry("2026-05-14_Evening_walk.html")
        // by gridItem id
        let video = try #require(e.assets[0].sidecar)
        #expect(video.date?.timeIntervalSinceReferenceDate == 818310973.14)
        #expect(video.placeName == "Riverside")
        // by file base name (gridItem id differs)
        let live = try #require(e.assets[1].sidecar)
        #expect(live.date?.timeIntervalSinceReferenceDate == 818310999.5)
    }

    @Test func readsMapVisits() throws {
        let e = try entry("2026-05-14_Evening_walk.html")
        let map = try #require(e.assets[2].sidecar)
        #expect(map.date == nil)
        #expect(map.visits.count == 2)
        #expect(map.visits[0].latitude == -23.55)
        #expect(map.visits[0].city == "Sao Paulo")
        #expect(map.visits[0].placeName == "Park")
        #expect(map.visits[1].city == nil)
    }

    @Test func skipsMacOSXJunk() throws {
        let all = try ExportParser.parse(folder: fixtureExport())
        #expect(all.count == 3)
        #expect(!all.contains { $0.sourceFile.contains("__MACOSX") || $0.sourceFile.contains("._") })
        #expect(all.map(\.day) == ["2026-05-14", "2026-12-16", "2026-12-17"])
    }

    @Test func unknownClassIsKept() throws {
        let e = try entry("2026-12-17_Mystery.html")
        #expect(e.assets.count == 1)
        #expect(e.assets[0].kind == .unknown)
        #expect(e.assets[0].file == "Resources/FUTURE-0005.heic")
        // sidecar that fails to decode is nil, not an error
        #expect(e.assets[0].sidecar == nil)
    }

    @Test func ignoresUnknownSidecarKeys() throws {
        let e = try entry("2026-12-16_Quarta.html")
        let s = try #require(e.assets[0].sidecar)
        #expect(s.placeName == "Home")
        #expect(s.date == nil)
    }

    // Ported from apple-journal-importer/tests/parser.test.ts
    @Test func extractsAssetsFromEveryAssetGrid() throws {
        let e = try parseHTML(
            """
            <div class="assetGrid">
              <div class="gridItem assetType_photo" id="AAA-111">
                <img src="../Resources/AAA-111.heic">
              </div>
            </div>
            <p>Some text between media groups</p>
            <div class="assetGrid">
              <div class="gridItem assetType_photo" id="BBB-222">
                <img src="../Resources/BBB-222.heic">
              </div>
              <div class="gridItem assetType_photo" id="CCC-333">
                <img src="../Resources/CCC-333.heic">
              </div>
            </div>
            """)
        #expect(
            e.assets.map(\.file) == [
                "Resources/AAA-111.heic", "Resources/BBB-222.heic", "Resources/CCC-333.heic",
            ])
    }

    @Test func extractsAssetWhenGridItemWrapperIsOmitted() throws {
        let e = try parseHTML(
            """
            <div class="assetGrid assetType_photo" id="FFF-666">
              <img src="../Resources/FFF-666.heic">
            </div>
            """)
        #expect(e.assets.count == 1)
        #expect(e.assets[0].file == "Resources/FFF-666.heic")
        #expect(e.assets[0].kind == .photo)
        #expect(e.assets[0].id == "FFF-666")
    }
}
