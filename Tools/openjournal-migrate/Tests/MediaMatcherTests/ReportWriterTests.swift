import AppleJournalExport
import CryptoKit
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

    /// Saves `results` as `matches.json` (as a run does), then writes the report.
    func write(_ entries: [ExportEntry], _ results: [MatchResult], issues: Int = 0) async throws -> String {
        try MatchStore.save(MatchFile(config: MatcherConfig(), results: results), out: out)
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
        // The header points to the one-click review.
        let header = String(html[..<html.range(of: "</header>")!.lowerBound])
        #expect(header.contains("<code>openjournal-migrate review --out &lt;this folder&gt;</code>"))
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
            let end = rest.range(of: "data-asset-id=")?.lowerBound ?? rest.range(of: "</main>")!.lowerBound
            return String(rest[..<end])
        }
        // Every automatic match can be corrected: the other candidates, "Not in Immich",
        // or keep the match (the default).
        let a = block("A")
        #expect(a.contains(#"data-decision="override""#) && a.contains("Wrong match"))
        #expect(a.contains(#"value="I2""#) && a.contains("thumbs/i-I2.jpg"))
        #expect(a.contains("Not in Immich") && a.contains("Keep the match"))
        #expect(a.contains("checked"))
        // No stored candidates: only "Not in Immich", "Leave out" (and keep).
        let b = block("B")
        #expect(b.contains(#"data-decision="override""#))
        #expect(occurrences(of: #"type="radio""#, in: b) == 3)
        #expect(b.contains("Not in Immich") && b.contains("Leave out"))
        // Review items are a different kind of decision.
        #expect(block("C").contains(#"data-decision="review""#))
        #expect(!block("C").contains("override"))
        // The saved file says which kind each decision is.
        #expect(ReportWriter.script.contains("kind: omit ? 'omit' : f.dataset.decision"))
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
            // Up to the opening tag of the next item, or the end of the list.
            let end = rest.range(of: "data-asset-id=").map {
                html[..<$0.lowerBound].range(of: "<", options: .backwards)!.lowerBound
            } ?? rest.range(of: "</main>")!.lowerBound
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

    @Test func reportIsTiedToMatchesFile() async throws {
        let f = try ReportFixture(pictures: ["A"], immich: [])
        let file = "Entries/2026-12-11.html"
        let entries = [ExportEntry(sourceFile: file, day: "2026-12-11", title: nil, assets: [f.asset("A")])]
        let results = [MatchResult(entryFile: file, assetId: "A", status: .unmatched)]
        func attribute(_ name: String, _ html: String) -> String? {
            guard let r = html.range(of: #"\#(name)=""#) else { return nil }
            return String(html[r.upperBound...].prefix { $0 != "\"" })
        }
        let html = try await f.write(entries, results)
        // The page and matches.json carry the same report id ...
        let id = try #require(attribute("data-report-id", html))
        let saved = try #require(try MatchStore.load(out: f.out))
        #expect(saved.reportId == id && id.count >= 32)
        // ... and the page knows the SHA-256 of matches.json as written, for decisions.json.
        let bytes = try Data(contentsOf: MatchStore.file(out: f.out))
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(attribute("data-matches", html) == sha)
        #expect(saved.results == results)
        // A new report is a new id.
        let again = try await f.write(entries, results)
        #expect(attribute("data-report-id", again) != id)
        // Without a matches.json (or with one from before schema 1) there is no report.
        let bare = try ReportFixture(pictures: ["A"], immich: [])
        let writer = ReportWriter(out: bare.out, exportRoot: bare.root, cache: bare.cache)
        await #expect(throws: (any Error).self) {
            _ = try await writer.write(entries: entries, results: results, parseIssues: 0)
        }
        try Data("[]".utf8).write(to: MatchStore.file(out: bare.out))
        await #expect(throws: (any Error).self) {
            _ = try await writer.write(entries: entries, results: results, parseIssues: 0)
        }
        #expect(try Data(contentsOf: MatchStore.file(out: bare.out)) == Data("[]".utf8))
    }

    @Test func reportKeepsAndLoadsDecisions() async throws {
        let f = try ReportFixture(pictures: ["A"], immich: [])
        let file = "Entries/2026-12-11.html"
        let entries = [ExportEntry(sourceFile: file, day: "2026-12-11", title: nil, assets: [f.asset("A")])]
        let html = try await f.write(entries, [MatchResult(entryFile: file, assetId: "A", status: .review, candidates: ["I1"])])
        let script = ReportWriter.script
        // Every choice is kept in the browser under a key with the report id.
        #expect(script.contains("localStorage.setItem(storeKey"))
        #expect(script.contains("localStorage.getItem(storeKey)"))
        #expect(script.contains("'openjournal-decisions:' + body.dataset.reportId"))
        #expect(script.contains("document.addEventListener('change'"))
        // A saved file can be loaded back.
        #expect(html.contains(#"<input type="file" id="load""#) && html.contains("Load decisions"))
        #expect(script.contains("new FileReader()") && script.contains("readAsText"))
        // decisions.json: {"schema": 1, "matches": <sha256 of matches.json>, "decisions": [...]}.
        #expect(script.contains("{ schema: 1, matches: fingerprint, decisions: decisions() }"))
        #expect(script.contains("var fingerprint = body.dataset.matches;"))
        #expect(script.contains("kind: omit ? 'omit' : f.dataset.decision"))
        #expect(script.contains("immichAssetId: omit || c.value === '' ? null : c.value"))
        // Still one hashed script and no inline handlers.
        #expect(occurrences(of: "<script", in: html) == 1)
        #expect(html.range(of: #"\son[a-z]+="#, options: .regularExpression) == nil)
        let hash = Data(SHA256.hash(data: Data(script.utf8))).base64EncodedString()
        // The policy sits in an attribute, so its quotes are escaped.
        #expect(html.contains("script-src &#39;sha256-\(hash)&#39;"))
        #expect(!script.contains("http") && !script.contains("fetch("))
    }

    @Test func everyItemCanBeLeftOut() async throws {
        let f = try ReportFixture(pictures: ["A", "B", "C", "D"], immich: ["I1"])
        let file = "Entries/2026-12-11.html"
        let entries = [
            ExportEntry(
                sourceFile: file, day: "2026-12-11", title: nil,
                assets: [f.asset("A"), f.asset("B"), f.asset("C"), f.asset("D", kind: .multiPinMap)]),
        ]
        let results = [
            MatchResult(entryFile: file, assetId: "A", status: .matched, immichAssetId: "I1", method: .time, distance: 0.2),
            MatchResult(entryFile: file, assetId: "B", status: .review, candidates: ["I1"]),
            MatchResult(entryFile: file, assetId: "C", status: .unmatched),
            MatchResult(entryFile: file, assetId: "D", status: .skipped),
        ]
        let html = try await f.write(entries, results)
        let main = String(html[..<html.range(of: "</main>")!.lowerBound])
        let parts = main.components(separatedBy: "data-asset-id=").dropFirst()
        #expect(parts.count == 4)
        for part in parts {
            #expect(occurrences(of: "data-omit", in: part) == 1)
            #expect(part.contains("Leave out"))
        }
        // Unmatched and skipped items start as kept; leaving out is a choice.
        for part in parts.suffix(2) {
            #expect(part.contains(#"data-decision="other""#))
            #expect(part.contains(#"data-keep checked"#))
        }
        // "Not in Immich" is told apart from "Leave out" and "Keep".
        #expect(parts.first!.contains("data-none") && parts.dropFirst().first!.contains("data-none"))
        // The matched item says which asset it holds, so a loaded choice of the same asset fits.
        #expect(parts.first!.contains(#"data-immich-asset-id="I1""#))
    }

    @Test func reportLabelsShiftedTime() async throws {
        let f = try ReportFixture(pictures: ["A", "B", "C"], immich: ["I1", "I2", "I3"])
        let file = "Entries/2026-12-11.html"
        let entries = [
            ExportEntry(sourceFile: file, day: "2026-12-11", title: nil, assets: ["A", "B", "C"].map { f.asset($0) }),
        ]
        let results = [
            MatchResult(
                entryFile: file, assetId: "A", status: .matched, immichAssetId: "I1", method: .timeShifted,
                distance: 0.3, timeDiff: 10800),
            MatchResult(
                entryFile: file, assetId: "B", status: .matched, immichAssetId: "I2", method: .timeShifted,
                distance: 0.7, timeDiff: 7201),
            MatchResult(
                entryFile: file, assetId: "C", status: .matched, immichAssetId: "I3",
                method: .timeShiftedAndPicture, distance: 0.2, timeDiff: 3599),
        ]
        let html = try await f.write(entries, results)
        func block(_ id: String) -> String {
            let found = html.range(of: #"data-asset-id="\#(id)""#)!
            let open = html[..<found.lowerBound].range(of: "<", options: .backwards)!.lowerBound
            let rest = html[found.upperBound...]
            // Up to the opening tag of the next item, or the end of the list.
            let end = rest.range(of: "data-asset-id=").map {
                html[..<$0.lowerBound].range(of: "<", options: .backwards)!.lowerBound
            } ?? rest.range(of: "</main>")!.lowerBound
            return String(html[open..<end])
        }
        #expect(block("A").contains("Matched by time · distance 0.300 · same second, 3 h shifted"))
        #expect(block("B").contains("same second, 2 h shifted"))
        #expect(block("C").contains("Matched by time and picture · distance 0.200 · same second, 1 h shifted"))
        #expect(!html.contains("taken 3 h apart"))
        // As strong as an exact time: listed under Check only above acceptDistance.
        #expect(!block("A").contains("chk") && block("B").contains("s-matched chk") && !block("C").contains("chk"))
        #expect(html.contains(#"<span class="n">1</span> to check"#))
        #expect(html.contains(#"<span class="n">3</span> by shifted time"#))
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
