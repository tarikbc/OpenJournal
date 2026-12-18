import AppleJournalExport
import Foundation
import Testing

@testable import MediaMatcher

/// An export root with one picture per asset id, and a cache with Immich thumbnails.
private struct ReportFixture {
    let root = tempFolder("oj-report-export")
    let out = tempFolder("oj-report-out")
    var cache: URL { out.appendingPathComponent("cache") }

    init(pictures: [String], immich: [String]) throws {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        for (i, id) in pictures.enumerated() {
            try TestPictures.jpeg(seed: i, width: 800, height: 600)
                .write(to: root.appendingPathComponent("Resources/\(id).jpg"))
        }
        for id in immich {
            let url = VisionComparer.thumbnailFile(cache: cache, immichAssetId: id)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try TestPictures.jpeg(seed: 0, width: 200, height: 150).write(to: url)
        }
    }

    func asset(_ id: String, kind: AssetKind = .photo, dated: Bool = true) -> ExportAsset {
        ExportAsset(
            id: id, kind: kind, file: "Resources/\(id).jpg",
            sidecar: dated ? Sidecar(date: Date(timeIntervalSince1970: 1_796_990_400)) : nil)
    }

    func write(_ entries: [ExportEntry], _ results: [MatchResult], issues: Int = 0) async throws -> String {
        let page = try await ReportWriter(out: out, exportRoot: root, cache: cache)
            .write(entries: entries, results: results, parseIssues: issues)
        #expect(page == out.appendingPathComponent("report.html"))
        return try String(contentsOf: page, encoding: .utf8)
    }
}

private func occurrences(of needle: String, in text: String) -> Int {
    text.components(separatedBy: needle).count - 1
}

@Suite struct ReportWriterTests {
    @Test func reportContainsEveryAssetAndNoNetworkURLs() async throws {
        let f = try ReportFixture(pictures: ["A", "B", "C", "D"], immich: ["I1", "I2"])
        let file = "Entries/2026-12-11_Walk.html"
        let entries = [
            ExportEntry(
                sourceFile: file, day: "2026-12-11", title: "Walk",
                assets: [f.asset("A"), f.asset("B"), f.asset("C", dated: false), f.asset("D", kind: .multiPinMap)]),
            ExportEntry(sourceFile: "Entries/2026-12-12.html", day: "2026-12-12", title: nil, assets: []),
        ]
        let results = [
            MatchResult(
                entryFile: file, assetId: "A", status: .matched, immichAssetId: "I1", method: .time,
                distance: 0.2),
            MatchResult(entryFile: file, assetId: "B", status: .review, candidates: ["I2", "I9"]),
            MatchResult(entryFile: file, assetId: "C", status: .unmatched, note: "no sidecar date"),
            MatchResult(entryFile: file, assetId: "D", status: .skipped),
        ]
        let html = try await f.write(entries, results, issues: 3)

        // Every asset is on the page, with its status.
        for (id, status) in [("A", "matched"), ("B", "review"), ("C", "unmatched"), ("D", "skipped")] {
            #expect(html.contains(#"data-asset-id="\#(id)""#))
            #expect(html.contains("s-\(status)"))
        }
        // Summary counts.
        #expect(html.contains(#"<span class="n">1</span> matched"#))
        #expect(html.contains(#"<span class="n">1</span> review"#))
        #expect(html.contains(#"<span class="n">1</span> unmatched"#))
        #expect(html.contains(#"<span class="n">1</span> skipped"#))
        #expect(html.contains(#"<span class="n">1</span> by time"#))
        #expect(html.contains(#"<span class="n">1</span> no sidecar date"#))
        #expect(html.contains(#"<span class="n">3</span> parse issues"#))
        // Review choices: each candidate and "Not in Immich".
        #expect(html.contains(#"value="I2""#) && html.contains(#"value="I9""#))
        #expect(html.contains(#"value="""#) && html.contains("Not in Immich"))
        #expect(html.contains(#"data-decision="review""#))
        #expect(html.contains("decisions.json"))
        // The empty entry has no section.
        #expect(!html.contains("2026-12-12.html"))

        // No network: no URLs, and every picture is a local file under thumbs/.
        #expect(!html.lowercased().contains("http://"))
        #expect(!html.lowercased().contains("https://"))
        #expect(!html.contains("//cdn") && !html.contains("<link"))
        let sources = html.components(separatedBy: #"src=""#).dropFirst()
            .map { String($0.prefix { $0 != "\"" }) }
        #expect(sources.count >= 6)
        for src in sources {
            #expect(src.hasPrefix("thumbs/"))
            #expect(FileManager.default.fileExists(atPath: f.out.appendingPathComponent(src).path))
        }
        // The matched Immich thumbnail is copied; a candidate without a cached one is a placeholder.
        #expect(sources.contains("thumbs/i-I1.jpg") && sources.contains("thumbs/i-I2.jpg"))
        #expect(!sources.contains("thumbs/i-I9.jpg"))
        // Only the page's own script and style.
        #expect(occurrences(of: "<script", in: html) == 1)
        #expect(occurrences(of: "<style", in: html) == 1)
        #expect(html.contains("Content-Security-Policy"))
    }

    @Test func reportOffersOverrideForMatches() async throws {
        let f = try ReportFixture(pictures: ["A", "B", "C"], immich: ["I1", "I2", "I3"])
        let file = "Entries/2026-12-11.html"
        let entries = [
            ExportEntry(
                sourceFile: file, day: "2026-12-11", title: nil,
                assets: [f.asset("A"), f.asset("B"), f.asset("C")]),
        ]
        let results = [
            MatchResult(
                entryFile: file, assetId: "A", status: .matched, immichAssetId: "I1",
                method: .timeAndPicture, distance: 0.1, candidates: ["I2"]),
            MatchResult(
                entryFile: file, assetId: "B", status: .matched, immichAssetId: "I3", method: .time,
                distance: 0.2),
            MatchResult(entryFile: file, assetId: "C", status: .review, candidates: ["I2"]),
        ]
        let html = try await f.write(entries, results)
        func block(_ id: String) -> String {
            let start = html.range(of: #"data-asset-id="\#(id)""#)!.upperBound
            let rest = html[start...]
            let end = rest.range(of: "data-asset-id=")?.lowerBound ?? rest.endIndex
            return String(rest[..<end])
        }
        // Every automatic match can be corrected: the other candidates, "Not in Immich",
        // or keep the match (the default).
        let a = block("A")
        #expect(a.contains(#"data-decision="override""#) && a.contains("Wrong match"))
        #expect(a.contains(#"value="I2""#) && a.contains("thumbs/i-I2.jpg"))
        #expect(a.contains("Not in Immich") && a.contains("Keep the match"))
        #expect(a.contains("checked"))
        // No stored candidates: only "Not in Immich" (and keep).
        let b = block("B")
        #expect(b.contains(#"data-decision="override""#))
        #expect(occurrences(of: #"type="radio""#, in: b) == 2)
        #expect(b.contains("Not in Immich"))
        // Review items are a different kind of decision.
        #expect(block("C").contains(#"data-decision="review""#))
        #expect(!block("C").contains("override"))
        // The saved file says which kind each decision is.
        #expect(ReportWriter.script.contains("kind: f.dataset.decision"))
    }

    @Test func reportCheckFilterListsRiskyMatches() async throws {
        let f = try ReportFixture(pictures: ["A", "B", "C", "D", "E"], immich: ["I1", "I2", "I3", "I4", "I5"])
        let file = "Entries/2026-12-11.html"
        let entries = [
            ExportEntry(
                sourceFile: file, day: "2026-12-11", title: nil,
                assets: ["A", "B", "C", "D", "E"].map { f.asset($0) }),
            ExportEntry(sourceFile: "Entries/2026-12-12.html", day: "2026-12-12", title: nil, assets: [f.asset("C")]),
        ]
        let results = [
            // Picture only: always worth a look.
            MatchResult(
                entryFile: file, assetId: "A", status: .matched, immichAssetId: "I1", method: .picture,
                distance: 0.45, timeDiff: 240),
            // A lone time match whose picture is above acceptDistance (0.62).
            MatchResult(
                entryFile: file, assetId: "B", status: .matched, immichAssetId: "I2", method: .time,
                distance: 0.7, timeDiff: 0),
            MatchResult(
                entryFile: file, assetId: "C", status: .matched, immichAssetId: "I3", method: .time,
                distance: 0.3, timeDiff: 0.4),
            MatchResult(
                entryFile: file, assetId: "D", status: .matched, immichAssetId: "I4",
                method: .timeAndPicture, distance: 0.4, timeDiff: 1),
            // The overlap zone: review, with the best candidate pre-selected.
            MatchResult(
                entryFile: file, assetId: "E", status: .review, distance: 0.55, candidates: ["I5", "I1"],
                timeDiff: 300, suggested: "I5"),
            MatchResult(entryFile: "Entries/2026-12-12.html", assetId: "C", status: .unmatched),
        ]
        let html = try await f.write(entries, results)
        func block(_ id: String) -> String {
            let found = html.range(of: #"data-asset-id="\#(id)""#)!
            let open = html[..<found.lowerBound].range(of: "<", options: .backwards)!.lowerBound
            let rest = html[found.upperBound...]
            let end = rest.range(of: "data-asset-id=")?.lowerBound ?? rest.endIndex
            return String(html[open..<end])
        }
        // The filter, its rule, and its count.
        #expect(html.contains(#"data-filter-button="check""#))
        #expect(ReportWriter.css.contains(#"body[data-filter="check"] .asset:not(.chk)"#))
        #expect(ReportWriter.css.contains(#"body[data-filter="check"] .entry:not(:has(.chk))"#))
        #expect(html.contains(#"<span class="n">2</span> to check"#))
        #expect(block("A").contains("s-matched chk") && block("B").contains("s-matched chk"))
        #expect(!block("C").contains("chk") && !block("D").contains("chk") && !block("E").contains("chk"))
        // How far apart the two were taken.
        #expect(block("A").contains("taken 4 min apart"))
        #expect(block("C").contains("same second"))
        #expect(block("E").contains("taken 5 min apart"))
        // The suggestion is pre-selected, so accepting it is one save.
        #expect(block("E").contains(#"value="I5" checked"#))
        #expect(!block("E").contains(#"value="I1" checked"#))
    }

    @Test func timeApartWording() {
        #expect(ReportWriter.apart(0) == "same second")
        #expect(ReportWriter.apart(0.4) == "same second")
        #expect(ReportWriter.apart(1) == "taken 1 s apart")
        #expect(ReportWriter.apart(240) == "taken 4 min apart")
        #expect(ReportWriter.apart(3599) == "taken 1 h apart")
        #expect(ReportWriter.apart(7200) == "taken 2 h apart")
        #expect(ReportWriter.apart(3 * 86400) == "taken 3 days apart")
    }

    @Test func reportEscapesTitles() async throws {
        let f = try ReportFixture(pictures: ["A"], immich: [])
        let file = #"Entries/2026-12-11_"x"<b>.html"#
        let entries = [
            ExportEntry(
                sourceFile: file, day: "2026-12-11",
                title: #"<script>alert(1)</script> & "quotes" 'single'"#, assets: [f.asset("A")]),
        ]
        let results = [
            MatchResult(entryFile: file, assetId: "A", status: .review, candidates: [#"I"><img"#]),
        ]
        let html = try await f.write(entries, results)
        #expect(!html.contains("<script>alert(1)"))
        #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt; &amp; &quot;quotes&quot; &#39;single&#39;"))
        #expect(html.contains(#"data-entry-file="Entries/2026-12-11_&quot;x&quot;&lt;b&gt;.html""#))
        #expect(html.contains(#"value="I&quot;&gt;&lt;img""#))
        #expect(!html.contains("<b>"))
        #expect(occurrences(of: "<script", in: html) == 1)
    }

    @Test func reportShowsEachKeyOnce() async throws {
        let f = try ReportFixture(pictures: ["A", "B"], immich: [])
        let file = "Entries/2026-12-11.html"
        let twin = ExportAsset(id: "A", kind: .photo, file: "Resources/B.jpg", sidecar: nil)
        let entries = [ExportEntry(sourceFile: file, day: "2026-12-11", title: nil, assets: [f.asset("A"), twin])]
        let results = [MatchResult(entryFile: file, assetId: "A", status: .unmatched, file: "Resources/A.jpg")]
        let html = try await f.write(entries, results)
        #expect(occurrences(of: #"data-asset-id="A""#, in: html) == 1)
    }

    @Test func rerunKeepsExistingThumbnails() async throws {
        let f = try ReportFixture(pictures: ["A"], immich: [])
        let file = "Entries/2026-12-11.html"
        let entries = [ExportEntry(sourceFile: file, day: "2026-12-11", title: nil, assets: [f.asset("A")])]
        let results = [MatchResult(entryFile: file, assetId: "A", status: .unmatched)]
        _ = try await f.write(entries, results)
        let thumbs = f.out.appendingPathComponent("thumbs")
        let names = try FileManager.default.contentsOfDirectory(atPath: thumbs.path)
        #expect(names.count == 1)
        let path = thumbs.appendingPathComponent(names[0]).path
        let before = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        try await Task.sleep(for: .milliseconds(20))
        _ = try await f.write(entries, results)
        let after = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        #expect(before == after)
    }
}
