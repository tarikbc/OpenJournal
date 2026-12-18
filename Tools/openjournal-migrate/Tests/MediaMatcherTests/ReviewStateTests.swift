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

    @Test func decisionsFileIsSchema2AndAtomic() throws {
        let out = tempFolder("oj-review")
        var s = Book().state(DecisionsFile(matches: "abc"))
        try s.decide(item: 0, choice: "move")
        try s.decide(item: 1, choice: "none")
        try DecisionStore.save(s.decisions, out: out)
        // Written atomically: no temporary file is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["decisions.json"])
        let data = try Data(contentsOf: DecisionStore.file(out: out))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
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
        // A damaged file or an unknown schema is an error, never silently replaced.
        try Data("{\"schema\": 2, \"media\": [".utf8).write(to: DecisionStore.file(out: out))
        #expect(throws: (any Error).self) { try DecisionStore.load(out: out, matches: "abc") }
        try Data(#"{"schema": 3, "matches": "abc", "media": [], "days": []}"#.utf8).write(to: DecisionStore.file(out: out))
        #expect(throws: (any Error).self) { try DecisionStore.load(out: out, matches: "abc") }
    }

    @Test func choicesFromAnotherMatchesFileCarryOverWhenTheyStillFit() throws {
        let out = tempFolder("oj-review")
        let walk = "Entries/2026-03-04_Walk.html"
        let old = DecisionsFile(
            matches: "old",
            media: [
                MediaDecision(kind: .review, entryFile: walk, assetId: "W1", immichAssetId: "S3"),  // fits
                MediaDecision(kind: .review, entryFile: walk, assetId: "W2", immichAssetId: "GONE"),  // no longer a candidate
                MediaDecision(kind: .review, entryFile: walk, assetId: "W3", immichAssetId: nil),  // now matched
                MediaDecision(kind: .omit, entryFile: walk, assetId: "W3", immichAssetId: nil),  // fits any item
                MediaDecision(kind: .override, entryFile: walk, assetId: "W3", immichAssetId: nil),  // fits a match
                MediaDecision(kind: .omit, entryFile: walk, assetId: "NOPE", immichAssetId: nil),  // no such item
            ],
            days: [
                DayDecision(entryFile: "Entries/2026-03-03_Late.html", from: "2026-03-03", to: "2026-03-02"),
                DayDecision(entryFile: "Entries/2026-03-03_Same.html", from: "2026-03-05", to: "2026-03-06"),
            ])
        try DecisionStore.save(old, out: out)
        let loaded = try DecisionStore.load(out: out, matches: "new")
        #expect(!loaded.sameMatches)
        // The old file is kept aside.
        let backup = try #require(loaded.backup)
        #expect(backup.lastPathComponent.hasPrefix("decisions-") && backup.lastPathComponent != "decisions.json")
        #expect(try Data(contentsOf: backup) == Data(contentsOf: DecisionStore.file(out: out)))
        let book = Book()
        let kept = DecisionStore.fitting(loaded.decisions, entries: book.entries, results: book.results)
        #expect(kept.matches == "new")
        #expect(kept.media == [old.media[0], old.media[3], old.media[4]])
        #expect(kept.days == [old.days[0]])
    }
}
