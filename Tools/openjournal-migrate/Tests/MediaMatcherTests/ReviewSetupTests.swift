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

    /// A new match run: new results, and a new report id (as every run stamps one).
    func rematch(_ results: [MatchResult]) throws {
        try MatchStore.save(MatchFile(config: MatcherConfig(), results: results, reportId: UUID().uuidString), out: out)
    }

    static let late = "Entries/2026-03-03_Late.html", same = "Entries/2026-03-03_Same.html"
    static let first = "Entries/2026-03-01_First.html"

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

    @Test func afterANewMatchRunOnlyTheSamePhotoQuestionsKeepTheirAnswers() throws {
        let f = try MatchedFolder()
        // Run 1: P1 has candidates A and B; the review picks A.
        var state = try ReviewSetup.prepare(try f.options()).state
        try state.decide(item: 1, choice: "c0")
        try DecisionStore.save(state.decisions, out: f.out)
        // Run 2: the same candidates in another order: the same question, the answer stays.
        try f.rematch([
            MatchResult(entryFile: MatchedFolder.late, assetId: "P1", status: .review, candidates: ["B", "A"], suggested: "B", immichLocalDateTime: "2026-03-02T23:30:00.000Z"),
            MatchResult(entryFile: MatchedFolder.same, assetId: "P2", status: .matched, immichAssetId: "C", method: .time, immichLocalDateTime: "2026-03-03T10:00:00.000Z"),
        ])
        let again = try ReviewSetup.prepare(try f.options())
        #expect(again.state.choice(for: 1) == "c1")
        #expect(again.notes.count == 1 && again.notes[0].contains("kept 1 of 1 photo choices"))
        #expect(again.notes[0].contains("day answers are asked again"))
        // The new file belongs to this matches.json; the old one is kept aside.
        let saved = try DecisionStore.load(out: f.out, matches: f.sha)
        #expect(saved.sameMatches && saved.decisions.media.count == 1 && saved.decisions.days.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.out.path).contains { $0.hasPrefix("decisions-") })
        // Run 3: other candidates: asked again.
        try f.rematch([
            MatchResult(entryFile: MatchedFolder.late, assetId: "P1", status: .review, candidates: ["B", "D"]),
            MatchResult(entryFile: MatchedFolder.same, assetId: "P2", status: .matched, immichAssetId: "C", method: .time, immichLocalDateTime: "2026-03-03T10:00:00.000Z"),
        ])
        let third = try ReviewSetup.prepare(try f.options())
        #expect(third.state.items.allSatisfy { third.state.choice(for: $0.id) == nil })
        #expect(third.notes.count == 1 && third.notes[0].contains("kept 0 of 1"))
    }

    @Test func aKeptDayDoesNotAnswerANewMove() throws {
        // Sequence A. Run 1: Late's photo has no day, so "Which entry belongs to 03-02?" is asked;
        // the answer is "Keep all".
        let f = try MatchedFolder()
        try f.rematch([
            MatchResult(entryFile: MatchedFolder.late, assetId: "P1", status: .review, candidates: ["A", "B"]),
            MatchResult(entryFile: MatchedFolder.same, assetId: "P2", status: .matched, immichAssetId: "C", method: .time, immichLocalDateTime: "2026-03-03T10:00:00.000Z"),
        ])
        var state = try ReviewSetup.prepare(try f.options()).state
        guard case .which = state.items[0].kind else { Issue.record("no question in run 1"); return }
        try state.decide(item: 0, choice: "keep")
        try DecisionStore.save(state.decisions, out: f.out)
        // Run 2: Late's photo is now suggested, from 03-02: "Move Late to 03-02" is a new
        // question, and the old "Keep" must not answer it.
        try f.rematch([
            MatchResult(entryFile: MatchedFolder.late, assetId: "P1", status: .review, candidates: ["A", "B"], suggested: "A", immichLocalDateTime: "2026-03-02T23:30:00.000Z"),
            MatchResult(entryFile: MatchedFolder.same, assetId: "P2", status: .matched, immichAssetId: "C", method: .time, immichLocalDateTime: "2026-03-03T10:00:00.000Z"),
        ])
        let run2 = try ReviewSetup.prepare(try f.options())
        guard case .move(let m) = run2.state.items[0].kind else { Issue.record("no move in run 2"); return }
        #expect(m.entryFile == MatchedFolder.late && m.to == "2026-03-02")
        #expect(run2.state.choice(for: 0) == nil && run2.state.decisions.days.isEmpty)
    }

    @Test func anOldMoveDoesNotStackWithANewOne() throws {
        // Sequence B. Run 1: "Move Late 03-03 -> 03-02", chosen.
        let f = try MatchedFolder()
        var state = try ReviewSetup.prepare(try f.options()).state
        guard case .move = state.items[0].kind else { Issue.record("no move in run 1"); return }
        try state.decide(item: 0, choice: "move")
        try DecisionStore.save(state.decisions, out: f.out)
        // Run 2: Late's photo is from its own day; First's photo is from 03-02: "Move First
        // 03-01 -> 03-02". Keeping Late's old move would put two entries on 03-02 unasked.
        try f.rematch([
            MatchResult(entryFile: MatchedFolder.late, assetId: "P1", status: .review, candidates: ["A", "B"], suggested: "A", immichLocalDateTime: "2026-03-03T08:00:00.000Z"),
            MatchResult(entryFile: MatchedFolder.same, assetId: "P2", status: .matched, immichAssetId: "C", method: .time, immichLocalDateTime: "2026-03-03T10:00:00.000Z"),
            MatchResult(entryFile: MatchedFolder.first, assetId: "P3", status: .matched, immichAssetId: "E", method: .time, immichLocalDateTime: "2026-03-02T09:00:00.000Z"),
        ])
        let run2 = try ReviewSetup.prepare(try f.options())
        guard case .move(let m) = run2.state.items[0].kind else { Issue.record("no move in run 2"); return }
        #expect(m.entryFile == MatchedFolder.first && m.to == "2026-03-02")
        #expect(run2.state.decisions.days.isEmpty && run2.state.choice(for: 0) == nil)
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
