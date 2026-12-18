import Foundation
import Testing

@testable import AppleJournalExport

private func fixtureExport() throws -> URL {
    let url = try #require(Bundle.module.url(forResource: "Fixtures/Export", withExtension: nil))
    return url
}

private func entry(_ file: String) throws -> ExportEntry {
    let all = try ExportParser.parse(folder: fixtureExport()).entries
    return try #require(all.first { $0.sourceFile.hasSuffix(file) })
}

private func parseHTML(_ body: String, file: String = "2024-01-01.html") throws -> ExportEntry {
    let html = "<!DOCTYPE html><html><head></head><body>\(body)</body></html>"
    return try #require(
        ExportParser.parseEntry(
            html: Data(html.utf8), fileName: file, sourceFile: "Entries/\(file)", exportRoot: nil
        ).entry)
}

/// Builds a temporary export folder from `entries` (name -> body) and `resources` (name -> bytes).
private func makeExport(entries: [String: String], resources: [String: String] = [:]) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("oj-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("Entries"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)
    for (name, body) in entries {
        try Data("<html><body>\(body)</body></html>".utf8).write(
            to: root.appendingPathComponent("Entries/\(name)"))
    }
    for (name, content) in resources {
        try Data(content.utf8).write(to: root.appendingPathComponent("Resources/\(name)"))
    }
    return root
}

private func headerEntry(_ header: String, file: String) -> (entry: ExportEntry?, issues: [ParseIssue]) {
    ExportParser.parseEntry(
        html: Data(#"<html><body><div class="pageContainer"><div class="pageHeader">\#(header)</div></div></body></html>"#.utf8),
        fileName: file, sourceFile: "Entries/\(file)", exportRoot: nil)
}

private func photoBody(id: String, file: String) -> String {
    #"<div class="assetGrid"><div class="gridItem assetType_photo" id="\#(id)"><img class="asset_image" src="../Resources/\#(file)"></div></div>"#
}

@Suite struct ExportParserTests {
    @Test func parsesEntryDayAndTitle() throws {
        let e = try entry("2026-05-14_Evening_walk.html")
        #expect(e.day == "2026-05-14")
        #expect(e.title == "Evening walk")
        #expect(e.sourceFile == "Entries/2026-05-14_Evening_walk.html")
    }

    @Test func headerDateWins() throws {
        let r = headerEntry("Friday, 20 June 2025", file: "2025-06-21_X.html")
        #expect(r.entry?.day == "2025-06-20")
        #expect(r.entry?.fileDay == "2025-06-21")
        #expect(r.issues.isEmpty)
        let us = headerEntry("Friday, June 20, 2025", file: "2025-06-21.html")
        #expect(us.entry?.day == "2025-06-20")
    }

    @Test func missingHeaderUsesFileName() throws {
        let r = ExportParser.parseEntry(
            html: Data("<html><body><div class=\"title\">T</div></body></html>".utf8),
            fileName: "2025-06-21.html", sourceFile: "Entries/2025-06-21.html", exportRoot: nil)
        #expect(r.entry?.day == "2025-06-21")
        #expect(r.entry?.fileDay == "2025-06-21")
        #expect(r.issues.isEmpty)
    }

    @Test func unreadableHeaderIsReported() throws {
        let r = headerEntry("Sometime last summer", file: "2025-06-21.html")
        #expect(r.entry?.day == "2025-06-21")
        #expect(r.issues.map(\.kind) == [.headerDateUnreadable])
    }

    @Test func farHeaderIsReported() throws {
        let r = headerEntry("Monday, 16 June 2025", file: "2025-06-21.html")
        #expect(r.entry?.day == "2025-06-16")
        #expect(r.issues.map(\.kind) == [.headerDateFar])
        #expect(r.issues.first?.detail == "2025-06-21")
        // Exactly 2 days is not far.
        #expect(headerEntry("Thursday, 19 June 2025", file: "2025-06-21.html").issues.isEmpty)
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
        let result = try ExportParser.parse(folder: fixtureExport())
        let all = result.entries
        #expect(result.issues.map(\.kind) == [.badSidecar])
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

    @Test func badIdSidecarFallsBackToBaseName() throws {
        let root = try makeExport(
            entries: ["2026-01-02.html": photoBody(id: "GRID-1", file: "FILE-1.heic")],
            resources: [
                "FILE-1.heic": "x", "GRID-1.json": "not json",
                "FILE-1.json": #"{"date": 100.5}"#,
            ])
        let result = try ExportParser.parse(folder: root)
        #expect(result.entries[0].assets[0].sidecar?.date?.timeIntervalSinceReferenceDate == 100.5)
        #expect(result.issues.isEmpty)
    }

    @Test func partialSidecarKeepsDate() throws {
        let root = try makeExport(
            entries: ["2026-01-02.html": photoBody(id: "A", file: "A.heic")],
            resources: [
                "A.heic": "x",
                "A.json": #"{"date": 42.0, "placeName": 7, "visits": [{"latitude": "bad"}, {"latitude": 1, "longitude": 2}]}"#,
            ])
        let sidecar = try #require(try ExportParser.parse(folder: root).entries[0].assets[0].sidecar)
        #expect(sidecar.date?.timeIntervalSinceReferenceDate == 42.0)
        #expect(sidecar.placeName == nil)
        #expect(sidecar.visits == [Visit(latitude: 1, longitude: 2)])
    }

    @Test func invalidDayIsReported() throws {
        let body = photoBody(id: "A", file: "A.heic")
        let root = try makeExport(
            entries: [
                "2026-13-45_Bad.html": body, "garbage.html": body, "2026-02-30.html": body,
                "2026-02-10.html": body,
            ], resources: ["A.heic": "x"])
        let result = try ExportParser.parse(folder: root)
        #expect(result.entries.map(\.day) == ["2026-02-10"])
        #expect(result.issues.filter { $0.kind == .invalidFileName }.count == 3)
    }

    @Test func brokenFileIsReportedAndOthersParse() throws {
        let root = try makeExport(
            entries: ["2026-01-02.html": photoBody(id: "A", file: "A.heic"), "2026-01-03.txt": "x"],
            resources: ["A.heic": "x"])
        try Data([0xFF, 0xFE, 0x00]).write(to: root.appendingPathComponent("Entries/2026-01-04.html"))
        let result = try ExportParser.parse(folder: root)
        #expect(result.entries.contains { $0.day == "2026-01-02" })
        #expect(result.issues.contains { $0.kind == .nonHTMLFile })
    }

    @Test func hiddenFilesInEntriesAreSkipped() throws {
        let root = try makeExport(
            entries: [
                "2026-01-02.html": photoBody(id: "A", file: "A.heic"), ".DS_Store": "x", "._2026-01-02.html": "x",
                ".hidden": "x",
            ], resources: ["A.heic": "x"])
        let result = try ExportParser.parse(folder: root)
        #expect(result.entries.map(\.sourceFile) == ["Entries/2026-01-02.html"])
        #expect(result.issues.isEmpty)
    }

    @Test func missingMediaIsReported() throws {
        let root = try makeExport(
            entries: ["2026-01-02.html": photoBody(id: "A", file: "GONE.heic")])
        let result = try ExportParser.parse(folder: root)
        #expect(result.entries[0].assets[0].file == "Resources/GONE.heic")
        #expect(result.issues.map(\.kind) == [.missingMediaFile])
    }

    @Test func assetWithoutIdOrFileAndGridItemOutsideGrid() throws {
        let e = ExportParser.parseEntry(
            html: Data(
                #"<html><body><div class="gridItem assetType_photo"></div><div class="gridItem assetType_photo" id="Z"><img src="../Resources/Z.heic"></div></body></html>"#
                    .utf8),
            fileName: "2026-01-02.html", sourceFile: "Entries/2026-01-02.html", exportRoot: nil)
        #expect(e.entry?.assets.map(\.id) == ["Z"])
        #expect(Set(e.issues.map(\.kind)) == [.assetWithoutIdOrFile, .gridItemOutsideGrid])
    }

    @Test func emptyAndDuplicateAssetIdsAreReported() throws {
        func item(_ id: String?, _ file: String) -> String {
            let attr = id.map { #" id="\#($0)""# } ?? ""
            return #"<div class="gridItem assetType_photo"\#(attr)><img class="asset_image" src="../Resources/\#(file)"></div>"#
        }
        let html = #"<html><body><div class="assetGrid">"#
            + item("A", "A.heic") + item("A", "A2.heic") + item(nil, "E.heic") + item(nil, "F.heic")
            + "</div></body></html>"
        let e = ExportParser.parseEntry(
            html: Data(html.utf8), fileName: "2026-01-02.html", sourceFile: "Entries/2026-01-02.html",
            exportRoot: nil)
        // Every asset is kept; the import decides. The problems are reported.
        #expect(e.entry?.assets.map(\.id) == ["A", "A", "", ""])
        #expect(e.issues.map(\.kind) == [.duplicateAssetId, .emptyAssetId, .emptyAssetId, .duplicateAssetId])
        #expect(e.issues.map(\.detail) == ["A", "Resources/E.heic", "Resources/F.heic", "Resources/F.heic"])
        // The same id in two entries is no problem: the key holds the entry file.
        let other = ExportParser.parseEntry(
            html: Data((#"<html><body><div class="assetGrid">"# + item("A", "A.heic") + "</div></body></html>").utf8),
            fileName: "2026-01-03.html", sourceFile: "Entries/2026-01-03.html", exportRoot: nil)
        #expect(other.issues.isEmpty)
    }

    @Test func emptyAssetGridIsIgnored() throws {
        let e = ExportParser.parseEntry(
            html: Data(
                #"<html><body><p class="p1"><span class="s1"><div class="pageContainer"><div class="pageHeader">Friday, 2 January 2026</div><div class="assetGrid"></div><div class="title">T</div></div></span></p></body></html>"#
                    .utf8),
            fileName: "2026-01-02.html", sourceFile: "Entries/2026-01-02.html", exportRoot: nil)
        #expect(e.entry?.assets.isEmpty == true)
        #expect(e.issues.isEmpty)
    }

    @Test func exportRootMayBeNestedFolder() throws {
        let root = try makeExport(entries: ["2026-01-02.html": photoBody(id: "A", file: "A.heic")])
        let outer = FileManager.default.temporaryDirectory.appendingPathComponent("oj-outer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outer, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: root, to: outer.appendingPathComponent("AppleJournalEntries"))
        let parsed = try ExportParser.parse(folder: outer)
        #expect(parsed.entries.count == 1)
        #expect(parsed.root.standardizedFileURL == outer.appendingPathComponent("AppleJournalEntries").standardizedFileURL)
        #expect(try ExportParser.parse(folder: outer.appendingPathComponent("AppleJournalEntries")).root.lastPathComponent == "AppleJournalEntries")
        #expect(throws: ExportParserError.self) {
            try ExportParser.parse(folder: FileManager.default.temporaryDirectory.appendingPathComponent("nope-\(UUID().uuidString)"))
        }
    }

    @Test func videoRewriteVariants() throws {
        func files(_ html: String) throws -> [String?] {
            try parseHTML(#"<div class="assetGrid">\#(html)</div>"#).assets.map(\.file)
        }
        let item = { (inner: String) in
            #"<div class="gridItem assetType_video" id="V">\#(inner)</div>"#
        }
        #expect(try files(item(#"<video src="../Resources/A.mov"></video>"#)) == ["Resources/A.mov"])
        #expect(try files(item(#"<VIDEO CLASS="asset_video"><SOURCE SRC="../Resources/B.mov"></VIDEO>"#)) == ["Resources/B.mov"])
        #expect(try files(item("<video><source src='../Resources/C.mov'></video>")) == ["Resources/C.mov"])
        #expect(try files(item(#"<audio controls><source src="../Resources/D.m4a"/></audio>"#)) == ["Resources/D.m4a"])
        #expect(try files(item(#"<video><source src="../Resources/E.mov"><source src="../Resources/F.mp4"></video>"#)) == ["Resources/E.mov"])
        #expect(try files(item(#"<video data-src="../Resources/X.mov"><source src="../Resources/G.mov"></video>"#)) == ["Resources/G.mov"])
        #expect(try files(item("<video><source src=../Resources/H.mov></video>")) == ["Resources/H.mov"])
    }

    @Test func nfdWeekdayIsUntitled() throws {
        let nfd = "Terça".decomposedStringWithCanonicalMapping
        let e = ExportParser.parseEntry(
            html: Data("<html><body></body></html>".utf8), fileName: "2026-12-15_\(nfd).html",
            sourceFile: "Entries/x.html", exportRoot: nil)
        #expect(e.entry?.title == nil)
        #expect(e.entry?.day == "2026-12-15")
    }

    @Test func duplicateDaysAreKept() throws {
        let body = photoBody(id: "A", file: "A.heic")
        let root = try makeExport(
            entries: ["2026-01-02_B.html": body, "2026-01-02_A.html": body, "2026-01-02_(1).html": body],
            resources: ["A.heic": "x"])
        let entries = try ExportParser.parse(folder: root).entries
        #expect(entries.count == 3)
        #expect(entries.map(\.sourceFile) == [
            "Entries/2026-01-02_(1).html", "Entries/2026-01-02_A.html", "Entries/2026-01-02_B.html",
        ])
    }

    @Test func doctypeWithEntityIsNotExpanded() throws {
        let html = #"<!DOCTYPE html [<!ENTITY xxe SYSTEM "file:///etc/hosts">]><html><body><div class="title">&xxe;</div></body></html>"#
        let e = ExportParser.parseEntry(
            html: Data(html.utf8), fileName: "2026-01-02.html", sourceFile: "Entries/x.html", exportRoot: nil)
        #expect(e.entry?.title?.contains("localhost") != true)
    }

    /// Runs only with OJ_REAL_EXPORT set. Prints counts and fixed messages only.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OJ_REAL_EXPORT"] != nil))
    func realExportCounts() {
        guard let result = realExport() else { return }
        var kinds: [String: Int] = [:]
        for a in result.entries.flatMap(\.assets) { kinds[a.kind.rawValue, default: 0] += 1 }
        var issues: [String: Int] = [:]
        for i in result.issues { issues[i.kind.rawValue, default: 0] += 1 }
        print("REAL entries=\(result.entries.count)")
        print("REAL assets per kind: \(kinds.sorted { $0.key < $1.key })")
        print("REAL issues per kind: \(issues.sorted { $0.key < $1.key })")
        #expect(issues["invalidFileName"] == nil)
        #expect(issues["invalidHTML"] == nil)
        let differing = result.entries.filter { $0.day != $0.fileDay }.count
        print("REAL header day differs from file name day: \(differing) of \(result.entries.count)")
    }
}
