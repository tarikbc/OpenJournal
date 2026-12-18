import AppleJournalExport
import Foundation
import Testing

@testable import MediaMatcher

/// Two days: 03-03 has `late` (photos from the empty 03-02) and `same`; 03-04 has `walk` with
/// a burst in review (suggestion S2) and a photo in review without a suggestion.
private struct Book {
    let entries: [ExportEntry]
    let results: [MatchResult]

    init() {
        func photo(_ id: String, kind: AssetKind = .photo, ext: String = "heic") -> ExportAsset {
            ExportAsset(id: id, kind: kind, file: "Resources/\(id).\(ext)", sidecar: nil)
        }
        let late = "Entries/2026-03-03_Late.html", same = "Entries/2026-03-03_Same.html"
        let walk = "Entries/2026-03-04_Walk.html"
        entries = [
            ExportEntry(sourceFile: "Entries/2026-03-01.html", day: "2026-03-01", title: nil, assets: []),
            ExportEntry(sourceFile: late, day: "2026-03-03", title: "Late", assets: [photo("L1"), photo("L2")]),
            ExportEntry(sourceFile: same, day: "2026-03-03", title: "Same", assets: [photo("S1")]),
            ExportEntry(
                sourceFile: walk, day: "2026-03-04", title: "Walk <b>&",
                assets: [photo("W1"), photo("W2", kind: .video, ext: "mov"), photo("W3")]),
        ]
        func linked(_ file: String, _ id: String, _ local: String) -> MatchResult {
            MatchResult(
                entryFile: file, assetId: id, status: .matched, immichAssetId: "I\(id)", method: .time,
                immichLocalDateTime: local)
        }
        results = [
            linked(late, "L1", "2026-03-02T23:10:00.000Z"),
            linked(late, "L2", "2026-03-02T23:40:00.000Z"),
            linked(same, "S1", "2026-03-03T12:00:00.000Z"),
            MatchResult(
                entryFile: walk, assetId: "W1", status: .review, candidates: ["S1x", "S2", "S3"],
                timeDiff: 0, suggested: "S2", immichLocalDateTime: "2026-03-04T10:00:00.000Z"),
            MatchResult(
                entryFile: walk, assetId: "W2", status: .review, candidates: ["V1"], note: "edited copy?",
                timeDiff: 240),
            linked(walk, "W3", "2026-03-04T11:00:00.000Z"),
        ]
    }

    func state(_ decisions: DecisionsFile = DecisionsFile(matches: "sha")) -> ReviewState {
        ReviewState(entries: entries, results: results, decisions: decisions)
    }
}

/// The files a fake probe was asked about.
private final class Probed: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [String] = []
    func add(_ name: String) { lock.withLock { list.append(name) } }
    var names: [String] { lock.withLock { list } }
}

@Suite struct ReviewStateTests {
    @Test func itemsAreDatesFirstThenUncertainPhotosByDay() throws {
        let s = Book().state()
        #expect(s.items.count == 3)
        guard case .move(let m) = s.items[0].kind else { Issue.record("not a move"); return }
        #expect(m.entryFile == "Entries/2026-03-03_Late.html" && m.to == "2026-03-02" && m.strong)
        guard case .photo(let p) = s.items[1].kind, case .photo(let v) = s.items[2].kind else {
            Issue.record("not photos")
            return
        }
        // Only review items: the matched W3 is not asked.
        #expect(p.assetId == "W1" && p.candidates == ["S1x", "S2", "S3"] && p.suggested == "S2")
        #expect(p.title == "Walk <b>&" && p.day == "2026-03-04" && !p.isVideo)
        #expect(p.context == "same second")
        #expect(v.assetId == "W2" && v.isVideo && v.suggested == nil)
        #expect(v.context == "taken 4 min apart" && v.hint?.contains("edited copy") == true)
        #expect(s.items.allSatisfy { s.choice(for: $0.id) == nil })
        #expect(s.counts == ReviewCounts(dates: 1, datesLeft: 1, photos: 2, photosLeft: 2))
    }

    @Test func choicesBecomeDecisionsAndCanChange() throws {
        var s = Book().state()
        // The move: one click.
        try s.decide(item: 0, choice: "move")
        #expect(s.decisions.days == [DayDecision(entryFile: "Entries/2026-03-03_Late.html", from: "2026-03-03", to: "2026-03-02")])
        #expect(s.choice(for: 0) == "move")
        try s.decide(item: 0, choice: "keep")
        #expect(s.decisions.days == [DayDecision(entryFile: "Entries/2026-03-03_Late.html", from: "2026-03-03", to: "2026-03-03")])
        #expect(s.choice(for: 0) == "keep")
        // A photo: a candidate, then "Not in Immich", then "Leave out"; one decision each time.
        try s.decide(item: 1, choice: "c2")
        #expect(s.decisions.media == [MediaDecision(kind: .review, entryFile: "Entries/2026-03-04_Walk.html", assetId: "W1", immichAssetId: "S3")])
        #expect(s.choice(for: 1) == "c2")
        try s.decide(item: 1, choice: "none")
        #expect(s.decisions.media == [MediaDecision(kind: .review, entryFile: "Entries/2026-03-04_Walk.html", assetId: "W1", immichAssetId: nil)])
        #expect(s.choice(for: 1) == "none")
        try s.decide(item: 2, choice: "omit")
        #expect(s.decisions.media.count == 2 && s.decisions.media[1].kind == .omit && s.decisions.media[1].immichAssetId == nil)
        #expect(s.choice(for: 2) == "omit")
        #expect(s.counts == ReviewCounts(dates: 1, datesLeft: 0, photos: 2, photosLeft: 0))
        // Bad choices change nothing.
        let before = s.decisions
        for (item, choice) in [(1, "c3"), (1, "c-1"), (1, "move"), (0, "c0"), (0, "e0"), (9, "keep"), (-1, "keep"), (1, "")] {
            #expect(throws: ReviewError.self) { try s.decide(item: item, choice: choice) }
        }
        #expect(s.decisions == before)
    }

    @Test func aPickFromShowMoreIsChoiceX() throws {
        var s = Book().state()
        let walk = "Entries/2026-03-04_Walk.html"
        try s.decide(item: 1, choice: "x", immichAssetId: "Q9")
        #expect(s.decisions.media == [
            MediaDecision(kind: .review, entryFile: walk, assetId: "W1", immichAssetId: "Q9", picked: "search"),
        ])
        #expect(s.choice(for: 1) == "x" && s.searchPick(for: 1) == "Q9")
        #expect(s.counts.photosLeft == 1)
        // A candidate sent as an extra is an ordinary pick.
        try s.decide(item: 1, choice: "x", immichAssetId: "S3")
        #expect(s.decisions.media == [MediaDecision(kind: .review, entryFile: walk, assetId: "W1", immichAssetId: "S3")])
        #expect(s.choice(for: 1) == "c2" && s.searchPick(for: 1) == nil)
        // x needs an id; a date item takes none.
        let before = s.decisions
        for (item, id) in [(1, nil), (1, ""), (0, "Q9")] as [(Int, String?)] {
            #expect(throws: ReviewError.self) { try s.decide(item: item, choice: "x", immichAssetId: id) }
        }
        #expect(s.decisions == before)
        // An id outside the candidates without the search mark is not an answer.
        let unmarked = Book().state(DecisionsFile(matches: "sha", media: [
            MediaDecision(kind: .review, entryFile: walk, assetId: "W1", immichAssetId: "Q9"),
        ]))
        #expect(unmarked.choice(for: 1) == nil)
    }

    @Test func aSearchPickIsSavedLoadedAndOldFilesStillLoad() throws {
        let out = tempFolder("oj-review")
        var s = Book().state(DecisionsFile(matches: "abc"))
        try s.decide(item: 1, choice: "x", immichAssetId: "Q9")
        try s.decide(item: 2, choice: "c0")
        try DecisionStore.save(s.decisions, out: out)
        let json = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: DecisionStore.file(out: out))) as? [String: Any])
        #expect(json["schema"] as? Int == 2)
        let media = try #require(json["media"] as? [[String: Any]])
        #expect(media[0]["picked"] as? String == "search" && media[0]["immichAssetId"] as? String == "Q9")
        // `picked` is left out of every other choice.
        #expect(!media[1].keys.contains("picked"))
        let loaded = try DecisionStore.load(out: out, matches: "abc")
        #expect(loaded.decisions == s.decisions)
        #expect(Book().state(loaded.decisions).choice(for: 1) == "x")
        // A file written before `picked` existed loads as before.
        let old = #"{"schema": 2, "matches": "abc", "days": [], "media": [{"kind": "review", "assetId": "W1", "entryFile": "Entries/2026-03-04_Walk.html", "immichAssetId": "S2"}]}"#
        try Data(old.utf8).write(to: DecisionStore.file(out: out))
        let again = try DecisionStore.load(out: out, matches: "abc").decisions
        #expect(again.media.first?.picked == nil && Book().state(again).choice(for: 1) == "c1")
    }

    @Test func aVideoIsWhatTheMatcherSearchesVideosFor() async throws {
        // A Live Photo with a .mov file is a photo; a video is a video; third-party media is a
        // video only when the probe reads its file as one (as in the matcher).
        let file = "Entries/2026-03-04_Walk.html"
        func asset(_ id: String, _ kind: AssetKind, _ ext: String) -> ExportAsset {
            ExportAsset(id: id, kind: kind, file: "Resources/\(id).\(ext)", sidecar: nil)
        }
        let assets = [
            asset("LV", .livePhoto, "mov"), asset("VV", .video, "mov"), asset("TV", .thirdPartyMedia, "jpg"),
            asset("TI", .thirdPartyMedia, "mov"), asset("TX", .thirdPartyMedia, "mp4"), asset("PH", .photo, "MOV"),
        ]
        let entries = [ExportEntry(sourceFile: file, day: "2026-03-04", title: "Walk", assets: assets)]
        let results = assets.map {
            MatchResult(entryFile: file, assetId: $0.id, status: .review, candidates: ["C-\($0.id)"])
        }
        func videos(_ s: ReviewState) -> [String: Bool] {
            var out: [String: Bool] = [:]
            for item in s.items { if case .photo(let p) = item.kind { out[p.assetId] = p.isVideo } }
            return out
        }
        let plain = ReviewState(entries: entries, results: results, decisions: DecisionsFile(matches: "sha"))
        #expect(videos(plain) == ["LV": false, "VV": true, "TV": false, "TI": false, "TX": false, "PH": false])
        // The probe reads only third-party media: TV is a video whatever its name, TI is a picture,
        // TX cannot be read (not a video).
        let probed = Probed()
        let keys = await ReviewState.probeVideos(entries: entries, results: results, root: URL(fileURLWithPath: "/x")) { url in
            probed.add(url.lastPathComponent)
            switch url.lastPathComponent {
            case "TV.jpg": return MediaInfo(isVideo: true, width: 4, height: 3, duration: 2)
            case "TI.mov": return MediaInfo(isVideo: false, width: 4, height: 3, duration: nil)
            default: throw MediaProbeError.unreadable(url.lastPathComponent)
            }
        }
        #expect(probed.names.sorted() == ["TI.mov", "TV.jpg", "TX.mp4"])
        #expect(keys == [Matcher.key(entryFile: file, assetId: "TV")])
        let state = ReviewState(entries: entries, results: results, decisions: DecisionsFile(matches: "sha"), probedVideos: keys)
        #expect(videos(state) == ["LV": false, "VV": true, "TV": true, "TI": false, "TX": false, "PH": false])
        // The page plays only the video's file and shows the Live Photo's candidate as a photo.
        let catalog = ReviewCatalog(state: state)
        #expect(catalog.journalVideos.map { catalog.journalFiles[$0] } == ["Resources/VV.mov"])
        let types = catalog.pages.compactMap { p in p.candidateTypes.map { (p.candidates ?? [], $0) } }
        #expect(types.first { $0.0 == [catalog.immichIds.firstIndex(of: "C-LV")!] }?.1 == ["IMAGE"])
        #expect(types.first { $0.0 == [catalog.immichIds.firstIndex(of: "C-TV")!] }?.1 == ["VIDEO"])
    }

    @Test func whichOneQuestion() throws {
        // 03-03 has two entries without photos; 03-02 is empty.
        let a = ExportEntry(sourceFile: "Entries/2026-03-03_A.html", day: "2026-03-03", title: "A", assets: [])
        let b = ExportEntry(sourceFile: "Entries/2026-03-03_B.html", day: "2026-03-03", title: nil, assets: [])
        let x = ExportEntry(sourceFile: "Entries/2026-03-01.html", day: "2026-03-01", title: nil, assets: [])
        var s = ReviewState(entries: [x, a, b], results: [], decisions: DecisionsFile(matches: "sha"))
        #expect(s.items.count == 1)
        guard case .which(let w) = s.items[0].kind else { Issue.record("not a question"); return }
        #expect(w.emptyDay == "2026-03-02" && w.entries.map(\.entryFile) == [a.sourceFile, b.sourceFile])
        // Picking B moves B and keeps A.
        try s.decide(item: 0, choice: "e1")
        #expect(Set(s.decisions.days) == [
            DayDecision(entryFile: a.sourceFile, from: "2026-03-03", to: "2026-03-03"),
            DayDecision(entryFile: b.sourceFile, from: "2026-03-03", to: "2026-03-02"),
        ])
        #expect(s.choice(for: 0) == "e1")
        // "Keep all" keeps both.
        try s.decide(item: 0, choice: "keep")
        #expect(Set(s.decisions.days.map(\.to)) == ["2026-03-03"] && s.decisions.days.count == 2)
        #expect(s.choice(for: 0) == "keep")
        #expect(throws: ReviewError.self) { try s.decide(item: 0, choice: "e2") }
    }

    @Test func dayAnswersFromElsewhereCountAsAnswered() throws {
        // The move item: an answer to a third day reads as "other" and is not left open.
        var move = Book().state(DecisionsFile(matches: "sha", days: [
            DayDecision(entryFile: "Entries/2026-03-03_Late.html", from: "2026-03-03", to: "2026-03-01"),
        ]))
        #expect(move.choice(for: 0) == "other")
        #expect(move.counts.datesLeft == 0)
        // An answer made for another day of the entry (a different `from`) still leaves it open.
        let stale = Book().state(DecisionsFile(matches: "sha", days: [
            DayDecision(entryFile: "Entries/2026-03-03_Late.html", from: "2026-03-04", to: "2026-03-01"),
        ]))
        #expect(stale.choice(for: 0) == nil)
        // A click replaces it.
        try move.decide(item: 0, choice: "keep")
        #expect(move.choice(for: 0) == "keep")
        // The which item: every entry answered, none to the empty day, one moved elsewhere → "other";
        // only some entries answered → still open.
        let a = ExportEntry(sourceFile: "Entries/2026-03-03_A.html", day: "2026-03-03", title: "A", assets: [])
        let b = ExportEntry(sourceFile: "Entries/2026-03-03_B.html", day: "2026-03-03", title: nil, assets: [])
        let x = ExportEntry(sourceFile: "Entries/2026-03-01.html", day: "2026-03-01", title: nil, assets: [])
        let both = ReviewState(entries: [x, a, b], results: [], decisions: DecisionsFile(matches: "sha", days: [
            DayDecision(entryFile: a.sourceFile, from: "2026-03-03", to: "2026-03-04"),
            DayDecision(entryFile: b.sourceFile, from: "2026-03-03", to: "2026-03-03"),
        ]))
        #expect(both.choice(for: 0) == "other")
        let one = ReviewState(entries: [x, a, b], results: [], decisions: DecisionsFile(matches: "sha", days: [
            DayDecision(entryFile: a.sourceFile, from: "2026-03-03", to: "2026-03-04"),
        ]))
        #expect(one.choice(for: 0) == nil)
    }

    @Test func decisionsFileIsSchema2AndAtomic() throws {
        let out = tempFolder("oj-review")
        var s = Book().state(DecisionsFile(matches: "abc"))
        try s.decide(item: 0, choice: "move")
        try s.decide(item: 1, choice: "none")
        // A first version of the file, then the real one: the save replaces the whole file at
        // once (a new file renamed over the old one), never writes into it.
        try DecisionStore.save(DecisionsFile(matches: "abc"), out: out)
        let firstInode = try FileManager.default.attributesOfItem(atPath: DecisionStore.file(out: out).path)[.systemFileNumber] as? Int
        try DecisionStore.save(s.decisions, out: out)
        let secondInode = try FileManager.default.attributesOfItem(atPath: DecisionStore.file(out: out).path)[.systemFileNumber] as? Int
        #expect(firstInode != nil && secondInode != nil && firstInode != secondInode)
        // No temporary file is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["decisions.json"])
        let data = try Data(contentsOf: DecisionStore.file(out: out))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        // Schema 2: exactly these keys, and no schema-1 "decisions" list.
        #expect(Set(json.keys) == ["schema", "matches", "media", "days"])
        #expect(json["schema"] as? Int == 2 && json["matches"] as? String == "abc")
        let media = try #require(json["media"] as? [[String: Any]])
        #expect(media.count == 1 && media[0]["kind"] as? String == "review")
        // "Not in Immich" is an explicit null.
        #expect(media[0].keys.contains("immichAssetId") && media[0]["immichAssetId"] is NSNull)
        let days = try #require(json["days"] as? [[String: String]])
        #expect(days == [["entryFile": "Entries/2026-03-03_Late.html", "from": "2026-03-03", "to": "2026-03-02"]])

        // Resume: the same matches.json loads every choice back.
        let loaded = try DecisionStore.load(out: out, matches: "abc")
        #expect(loaded.sameMatches && loaded.backup == nil && loaded.decisions == s.decisions)
        let again = Book().state(loaded.decisions)
        #expect(again.choice(for: 0) == "move" && again.choice(for: 1) == "none" && again.choice(for: 2) == nil)
        #expect(again.firstOpen == 2)
        // No file: nothing decided yet.
        let fresh = try DecisionStore.load(out: tempFolder("oj-review"), matches: "abc")
        #expect(fresh.decisions == DecisionsFile(matches: "abc") && fresh.sameMatches)
    }

    @Test func schema1FileFromTheReportLoads() throws {
        let out = tempFolder("oj-review")
        let text = """
            {"schema": 1, "matches": "abc", "decisions": [
              {"kind": "review", "assetId": "W1", "entryFile": "Entries/2026-03-04_Walk.html", "immichAssetId": "S2"},
              {"kind": "omit", "assetId": "W3", "entryFile": "Entries/2026-03-04_Walk.html", "immichAssetId": null}
            ]}
            """
        try Data(text.utf8).write(to: DecisionStore.file(out: out))
        let loaded = try DecisionStore.load(out: out, matches: "abc")
        #expect(loaded.sameMatches && loaded.decisions.days.isEmpty && loaded.decisions.media.count == 2)
        #expect(loaded.decisions.media[1] == MediaDecision(kind: .omit, entryFile: "Entries/2026-03-04_Walk.html", assetId: "W3", immichAssetId: nil))
        #expect(Book().state(loaded.decisions).choice(for: 1) == "c1")
        // Saved again, a schema-1 file becomes schema 2.
        try DecisionStore.save(loaded.decisions, out: out)
        let rewritten = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: DecisionStore.file(out: out))) as? [String: Any])
        #expect(rewritten["schema"] as? Int == 2 && rewritten["decisions"] == nil)
        #expect((rewritten["media"] as? [Any])?.count == 2 && (rewritten["days"] as? [Any])?.isEmpty == true)
        // A damaged file or an unknown schema is an error, never silently replaced.
        try Data("{\"schema\": 2, \"media\": [".utf8).write(to: DecisionStore.file(out: out))
        #expect(throws: (any Error).self) { try DecisionStore.load(out: out, matches: "abc") }
        try Data(#"{"schema": 3, "matches": "abc", "media": [], "days": []}"#.utf8).write(to: DecisionStore.file(out: out))
        #expect(throws: (any Error).self) { try DecisionStore.load(out: out, matches: "abc") }
    }

    @Test func carryOverKeepsOnlyPhotoChoicesForTheSameQuestion() throws {
        let file = "Entries/2026-03-04_Walk.html"
        func review(_ id: String, _ candidates: [String]) -> MatchResult {
            MatchResult(entryFile: file, assetId: id, status: .review, candidates: candidates)
        }
        func matched(_ id: String, _ asset: String, others: [String] = ["Z"]) -> MatchResult {
            MatchResult(entryFile: file, assetId: id, status: .matched, immichAssetId: asset, method: .time, candidates: others)
        }
        func d(_ kind: MediaDecision.Kind, _ id: String, _ asset: String?) -> MediaDecision {
            MediaDecision(kind: kind, entryFile: file, assetId: id, immichAssetId: asset)
        }
        let previous = [
            review("K1", ["A", "B"]), review("K2", ["A", "B"]), review("K3", ["A"]),
            matched("K4", "M"), matched("K5", "M"),
        ]
        let current = [
            review("K1", ["B", "A"]),  // same candidates, other order: same question
            review("K2", ["A", "C"]),  // other candidates
            matched("K3", "A"),  // now matched
            matched("K4", "M", others: ["Y"]),  // same match
            matched("K5", "N"),  // matched to another asset
            review("K6", ["A"]),  // new item
        ]
        let old = DecisionsFile(
            matches: "new",
            media: [
                d(.review, "K1", "A"), d(.review, "K2", "A"), d(.review, "K3", "A"), d(.omit, "K3", nil),
                d(.override, "K4", nil), d(.omit, "K4", nil), d(.override, "K5", nil), d(.review, "K6", "A"),
            ],
            days: [DayDecision(entryFile: file, from: "2026-03-04", to: "2026-03-04")])
        let kept = DecisionStore.fitting(old, previous: previous, results: current)
        #expect(kept.matches == "new")
        #expect(kept.media == [d(.review, "K1", "A"), d(.override, "K4", nil), d(.omit, "K4", nil)])
        // Day answers are always asked again: the questions may have changed.
        #expect(kept.days.isEmpty)
        // Without the earlier matches.json nothing can be compared: nothing is kept.
        #expect(DecisionStore.fitting(old, previous: nil, results: current) == DecisionsFile(matches: "new"))
    }

    @Test func carryOverKeepsASearchPickWhileTheItemIsInReview() throws {
        let file = "Entries/2026-03-04_Walk.html"
        func review(_ id: String, _ candidates: [String]) -> MatchResult {
            MatchResult(entryFile: file, assetId: id, status: .review, candidates: candidates)
        }
        func pick(_ id: String, _ asset: String) -> MediaDecision {
            MediaDecision(kind: .review, entryFile: file, assetId: id, immichAssetId: asset, picked: "search")
        }
        let previous = [review("K1", ["A"]), review("K2", ["A"]), review("K3", ["A"])]
        let current = [
            review("K1", ["A"]),  // the same question
            review("K2", ["B", "C"]),  // other candidates: the pick still names the asset
            MatchResult(entryFile: file, assetId: "K3", status: .matched, immichAssetId: "A", method: .time),
        ]
        let old = DecisionsFile(matches: "new", media: [pick("K1", "X1"), pick("K2", "X2"), pick("K3", "X3"), pick("K4", "X4")])
        let kept = DecisionStore.fitting(old, previous: previous, results: current)
        #expect(kept.media == [pick("K1", "X1"), pick("K2", "X2")])
    }

    @Test func decisionsForAnotherMatchesFileAreKeptAside() throws {
        let out = tempFolder("oj-review")
        let old = DecisionsFile(matches: String(repeating: "a", count: 64), media: [], days: [])
        try DecisionStore.save(old, out: out)
        let loaded = try DecisionStore.load(out: out, matches: "new")
        #expect(!loaded.sameMatches && loaded.previousMatches == old.matches && loaded.decisions.matches == "new")
        let backup = try #require(loaded.backup)
        #expect(backup.lastPathComponent.hasPrefix("decisions-") && backup.lastPathComponent != "decisions.json")
        #expect(try Data(contentsOf: backup) == Data(contentsOf: DecisionStore.file(out: out)))
        // A snapshot of matches.json is found by its SHA-256; a strange value never makes a path.
        let sha = String(repeating: "b", count: 64)
        try DecisionStore.keepSnapshot(Data("{}".utf8), sha: sha, out: out)
        #expect(DecisionStore.snapshot(sha: sha, out: out) == Data("{}".utf8))
        #expect(DecisionStore.snapshot(sha: "../../matches", out: out) == nil)
        #expect(DecisionStore.snapshot(sha: String(repeating: "c", count: 64), out: out) == nil)
    }
}
