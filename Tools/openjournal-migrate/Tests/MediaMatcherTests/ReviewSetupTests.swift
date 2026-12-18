import AppleJournalExport
import CryptoKit
import Foundation
import Testing

@testable import MediaMatcher

/// An extracted export with two entries on 2026-03-03 and one photo each, and an out folder
/// from a match run (matches.json of this matcher version, run.json with the export folder).
private struct MatchedFolder {
    let root = tempFolder("oj-setup-export")
    let out = tempFolder("oj-setup-out")

    init(matcherVersion: Int = Matcher.version, recordExport: Bool = true) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("Entries"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        for (name, id) in [("2026-03-03_Late", "P1"), ("2026-03-03_Same", "P2"), ("2026-03-01_First", "P3")] {
            let html = #"<html><body><div class="assetGrid"><div class="gridItem assetType_photo" id="\#(id)"><img class="asset_image" src="../Resources/\#(id).jpg"></div></div></body></html>"#
            try Data(html.utf8).write(to: root.appendingPathComponent("Entries/\(name).html"))
            try TestPictures.jpeg(seed: 0, width: 400, height: 300).write(to: root.appendingPathComponent("Resources/\(id).jpg"))
        }
        let results = [
            MatchResult(entryFile: "Entries/2026-03-03_Late.html", assetId: "P1", status: .review, candidates: ["A", "B"], suggested: "A", immichLocalDateTime: "2026-03-02T23:30:00.000Z"),
            MatchResult(entryFile: "Entries/2026-03-03_Same.html", assetId: "P2", status: .matched, immichAssetId: "C", method: .time, immichLocalDateTime: "2026-03-03T10:00:00.000Z"),
            MatchResult(entryFile: "Entries/2026-03-01_First.html", assetId: "P3", status: .unmatched),
        ]
        var file = MatchFile(config: MatcherConfig(), results: results)
        file.matcherVersion = matcherVersion
        try MatchStore.save(file, out: out)
        try MatchOptions.recordRun(
            out: out, immich: URL(string: "https://photos.example.org")!, config: MatcherConfig(),
            export: recordExport ? root : nil)
    }

    var sha: String {
        let data = try! Data(contentsOf: MatchStore.file(out: out))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func options(_ extra: String = "") throws -> ReviewOptions {
        try ReviewOptions.parse(
            ("review --out \(out.path) " + extra).split(separator: " ").map(String.init), environment: [:])
    }
}

@Suite struct ReviewSetupTests {
    @Test func optionsTakeTheOutFolderAndAnOptionalKey() throws {
        let o = try ReviewOptions.parse(
            ["review", "--out", "/o", "--export", "/e", "--no-open"], environment: ["IMMICH_API_KEY": "secret"])
        #expect(o.out.path == "/o" && o.export?.path == "/e" && !o.open && o.apiKey == "secret")
        var dumped = ""
        dump(o, to: &dumped)
        for text in ["\(o)", String(reflecting: o), dumped] { #expect(!text.contains("secret")) }
        let plain = try ReviewOptions.parse(["review", "--out=~/o"], environment: ["IMMICH_API_KEY": " "])
        #expect(plain.out.path == NSHomeDirectory() + "/o" && plain.export == nil && plain.open && plain.apiKey == nil)
        // --immich follows the rule of match: https, or http only to this Mac.
        let named = try ReviewOptions.parse(["review", "--out", "/o", "--immich", "https://photos.example.org/"], environment: [:])
        #expect(named.immich?.absoluteString == "https://photos.example.org/")
        #expect(try ReviewOptions.parse(["review", "--out", "/o", "--immich=http://127.0.0.1:2283"], environment: [:]).immich?.port == 2283)
        for bad in [["review"], ["match", "--out", "/o"], ["review", "--out"], ["review", "--out", "/o", "--fast"],
                    ["review", "--out", ""], ["review", "--export", "/e"],
                    ["review", "--out", "/o", "--immich", "http://photos.example.org"],
                    ["review", "--out", "/o", "--immich", "ftp://photos.example.org"],
                    ["review", "--out", "/o", "--immich", ""]] {
            #expect(throws: UsageError.self, "\(bad)") { try ReviewOptions.parse(bad, environment: [:]) }
        }
    }

    @Test func preparesTheItemsFromTheMatchRun() throws {
        let f = try MatchedFolder()
        let setup = try ReviewSetup.prepare(try f.options())
        // The export folder comes from run.json; the Immich address too.
        #expect(setup.export.root.standardizedFileURL.path == f.root.standardizedFileURL.path)
        #expect(setup.immich?.absoluteString == "https://photos.example.org")
        #expect(setup.matches == f.sha && setup.notes.isEmpty)
        // 03-02 is empty; Late's photo is from 03-02: one move, then one photo.
        #expect(setup.state.counts == ReviewCounts(dates: 1, datesLeft: 1, photos: 1, photosLeft: 1))
        // Reading matches.json never changes it.
        #expect(f.sha == setup.matches)
    }

    @Test func resumesWhereItStopped() throws {
        let f = try MatchedFolder()
        var state = try ReviewSetup.prepare(try f.options()).state
        try state.decide(item: 0, choice: "move")
        try DecisionStore.save(state.decisions, out: f.out)
        let again = try ReviewSetup.prepare(try f.options())
        #expect(again.state.choice(for: 0) == "move" && again.state.firstOpen == 1)
        #expect(again.notes.isEmpty)
    }

    @Test func choicesForAnEarlierMatchesFileAreCarriedOver() throws {
        let f = try MatchedFolder()
        let old = DecisionsFile(
            matches: "earlier",
            media: [
                MediaDecision(kind: .review, entryFile: "Entries/2026-03-03_Late.html", assetId: "P1", immichAssetId: "B"),
                MediaDecision(kind: .review, entryFile: "Entries/2026-03-03_Late.html", assetId: "P1", immichAssetId: "GONE"),
            ])
        try DecisionStore.save(old, out: f.out)
        let setup = try ReviewSetup.prepare(try f.options())
        #expect(setup.state.choice(for: 1) == "c1")
        #expect(setup.notes.count == 1 && setup.notes[0].contains("1 of 2"))
        // The new file belongs to this matches.json; the old one is kept aside.
        let saved = try DecisionStore.load(out: f.out, matches: f.sha)
        #expect(saved.sameMatches && saved.decisions.media.count == 1)
        let names = try FileManager.default.contentsOfDirectory(atPath: f.out.path)
        #expect(names.contains { $0.hasPrefix("decisions-") })
    }

    @Test func theKeyGoesOnlyToAnAddressMatchWouldAccept() async throws {
        // A good address: a client for the previews.
        let good = try MatchedFolder()
        let setup = try ReviewSetup.prepare(try good.options())
        #expect(setup.immichProblem == nil)
        #expect(setup.client(apiKey: "test-key", session: URLSession(configuration: .ephemeral)) != nil)
        #expect(setup.client(apiKey: nil, session: URLSession(configuration: .ephemeral)) == nil)

        // run.json names a plain-http address on another machine (edited, or damaged): the key
        // is never sent there, and the review says why in one line.
        let (host, session) = StubURLProtocol.install { _ in StubReply(status: 200, body: TestPictures.jpeg(seed: 0, width: 100, height: 75)) }
        let f = try MatchedFolder()
        let run = f.out.appendingPathComponent("run.json")
        try Data(#"{"immich": "http://\#(host)", "matcherVersion": 4, "export": "\#(f.root.path)"}"#.utf8).write(to: run)
        let unsafe = try ReviewSetup.prepare(try f.options())
        #expect(unsafe.immich == nil)
        let problem = try #require(unsafe.immichProblem)
        #expect(problem.contains("not sent") && !problem.contains(host))
        #expect(unsafe.client(apiKey: "test-key", session: session) == nil)
        let pictures = ReviewPictures(
            exportRoot: f.root, out: f.out, client: unsafe.client(apiKey: "test-key", session: session), session: session)
        #expect(await pictures.immich(id: "A") == nil)
        #expect(StubURLProtocol.requests(host).isEmpty)

        // --immich must be the address of the match run.
        let same = try ReviewSetup.prepare(try good.options("--immich https://PHOTOS.example.org/api"))
        #expect(same.immich.map(MatchOptions.serverKey) == "https://photos.example.org")
        do {
            _ = try ReviewSetup.prepare(try good.options("--immich https://other.example.org"))
            Issue.record("another server was accepted")
        } catch let e as UsageError {
            #expect(e.message.contains("another Immich server"))
        }
        // With no address recorded, --immich is used as given.
        let none = try MatchedFolder()
        try Data(#"{"immich": "", "export": "\#(none.root.path)"}"#.utf8).write(to: none.out.appendingPathComponent("run.json"))
        #expect(try ReviewSetup.prepare(try none.options()).immich == nil)
        #expect(try ReviewSetup.prepare(try none.options("--immich https://photos.example.org")).immich != nil)
    }

    @Test func refusesWhatItCannotUse() throws {
        // No matches.json.
        let empty = tempFolder("oj-setup-out")
        #expect(throws: UsageError.self) {
            try ReviewSetup.prepare(try ReviewOptions.parse(["review", "--out", empty.path], environment: [:]))
        }
        // matches.json of an older matcher: no photo days, so run match again first.
        let old = try MatchedFolder(matcherVersion: 3)
        do {
            _ = try ReviewSetup.prepare(try old.options())
            Issue.record("an older matches.json was accepted")
        } catch let e as UsageError {
            #expect(e.message.contains("Run match again"))
        }
        // No export folder recorded and none given.
        let bare = try MatchedFolder(recordExport: false)
        #expect(throws: UsageError.self) { try ReviewSetup.prepare(try bare.options()) }
        #expect(try ReviewSetup.prepare(try bare.options("--export \(bare.root.path)")).state.items.count == 2)
        // A damaged decisions.json is left alone.
        let f = try MatchedFolder()
        try Data("{".utf8).write(to: DecisionStore.file(out: f.out))
        #expect(throws: UsageError.self) { try ReviewSetup.prepare(try f.options()) }
        #expect(try Data(contentsOf: DecisionStore.file(out: f.out)) == Data("{".utf8))
    }
}
