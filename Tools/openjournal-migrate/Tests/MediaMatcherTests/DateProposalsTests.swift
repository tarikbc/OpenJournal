import AppleJournalExport
import Foundation
import Testing

@testable import MediaMatcher

/// A small journal: entries by day, each with photos whose Immich local day is given.
private struct Journal {
    var entries: [ExportEntry] = []
    var results: [MatchResult] = []

    /// An entry on `day` with one matched photo per day in `photos` (its Immich local day).
    mutating func add(
        _ name: String, on day: String, photos: [String] = [], suggested: [String] = [],
        undecided: Int = 0
    ) {
        let file = "Entries/\(day)_\(name).html"
        var assets: [ExportAsset] = []
        for (i, p) in photos.enumerated() {
            let id = "\(name)-m\(i)"
            assets.append(ExportAsset(id: id, kind: .photo, file: "Resources/\(id).heic", sidecar: nil))
            results.append(
                MatchResult(
                    entryFile: file, assetId: id, status: .matched, immichAssetId: "I-\(id)",
                    method: .picture, immichLocalDateTime: "\(p)T12:00:00.000Z"))
        }
        for (i, p) in suggested.enumerated() {
            let id = "\(name)-s\(i)"
            assets.append(ExportAsset(id: id, kind: .photo, file: "Resources/\(id).heic", sidecar: nil))
            results.append(
                MatchResult(
                    entryFile: file, assetId: id, status: .review, candidates: ["I-\(id)"],
                    suggested: "I-\(id)", immichLocalDateTime: "\(p)T12:00:00.000Z"))
        }
        for i in 0..<undecided {
            let id = "\(name)-r\(i)"
            assets.append(ExportAsset(id: id, kind: .photo, file: "Resources/\(id).heic", sidecar: nil))
            results.append(
                MatchResult(entryFile: file, assetId: id, status: .review, candidates: ["X", "Y"]))
        }
        entries.append(ExportEntry(sourceFile: file, day: day, title: name, assets: assets))
    }

    func file(_ name: String) -> String {
        entries.first { $0.title == name }!.sourceFile
    }

    var proposals: [DateProposal] {
        DateProposals.make(entries: entries, results: results)
    }

    func move(_ name: String, to: String, strong: Bool) -> DateProposal {
        let e = entries.first { $0.title == name }!
        return .move(DayMove(entryFile: e.sourceFile, from: e.day, to: to, strong: strong))
    }

    func which(_ emptyDay: String, _ names: [String]) -> DateProposal {
        .which(
            WhichOne(
                emptyDay: emptyDay,
                entries: names.map { n in
                    let e = entries.first { $0.title == n }!
                    return WhichEntry(entryFile: e.sourceFile, from: e.day)
                }))
    }
}

@Suite struct DateProposalsTests {
    @Test func photoDayIsTheMostCommonLocalDay() {
        var j = Journal()
        j.add("a", on: "2026-03-10", photos: ["2026-03-09", "2026-03-09", "2026-03-10"])
        // A suggestion counts; a review item without one does not.
        j.add("b", on: "2026-03-10", photos: ["2026-03-10"], suggested: ["2026-03-11", "2026-03-11"], undecided: 3)
        // A tie that includes the entry's day keeps the entry's day; any other tie is no day.
        j.add("c", on: "2026-03-10", photos: ["2026-03-09", "2026-03-10"])
        j.add("d", on: "2026-03-10", photos: ["2026-03-09", "2026-03-11"])
        j.add("e", on: "2026-03-10", undecided: 2)
        let index = MatchStore.index(j.results)
        func day(_ n: String) -> String? {
            DateProposals.photoDay(of: j.entries.first { $0.title == n }!, results: index)
        }
        #expect(day("a") == "2026-03-09")
        #expect(day("b") == "2026-03-11")
        #expect(day("c") == "2026-03-10")
        #expect(day("d") == nil)
        #expect(day("e") == nil)
    }

    @Test func unlinkedPhotosUseTheSidecarInTheEntrysOffset() {
        // Photo 1 is linked by time: its sidecar is 02:00 UTC, Immich says 23:00 local the day
        // before (UTC-3). Photos 2 and 3 are not linked: their sidecars (01:00 and 01:30 UTC)
        // fall on the day before in that offset too.
        let utc = { (h: Int, m: Int) in Date(timeIntervalSince1970: 1_773_100_800 + Double(h * 3600 + m * 60)) }  // 2026-03-10
        let file = "Entries/2026-03-10.html"
        let assets = [
            ExportAsset(id: "p1", kind: .photo, file: "Resources/p1.heic", sidecar: Sidecar(date: utc(2, 0))),
            ExportAsset(id: "p2", kind: .photo, file: "Resources/p2.heic", sidecar: Sidecar(date: utc(1, 0))),
            ExportAsset(id: "p3", kind: .video, file: "Resources/p3.mov", sidecar: Sidecar(date: utc(1, 30))),
            ExportAsset(id: "p4", kind: .photo, file: "Resources/p4.heic", sidecar: Sidecar(date: utc(14, 0))),
            ExportAsset(id: "map", kind: .multiPinMap, file: "Resources/map.png", sidecar: Sidecar(date: utc(14, 0))),
        ]
        let entry = ExportEntry(sourceFile: file, day: "2026-03-10", title: nil, assets: assets)
        let results = [
            MatchResult(
                entryFile: file, assetId: "p1", status: .matched, immichAssetId: "I1", method: .time,
                immichLocalDateTime: "2026-03-09T23:00:00.000Z"),
            MatchResult(entryFile: file, assetId: "p2", status: .unmatched),
            MatchResult(entryFile: file, assetId: "p3", status: .review, candidates: ["A", "B"]),
            MatchResult(entryFile: file, assetId: "p4", status: .unmatched),
            MatchResult(entryFile: file, assetId: "map", status: .skipped),
        ]
        // Votes: p1, p2, p3 on 03-09; p4 (11:00 local) and the map (skipped) not counted twice.
        #expect(DateProposals.photoDay(of: entry, results: MatchStore.index(results)) == "2026-03-09")
        // Without a time link in the entry there is no offset: only linked photos count.
        let noOffset = results.map { r -> MatchResult in
            var r = r
            if r.assetId == "p1" { r.method = .picture }
            return r
        }
        #expect(DateProposals.photoDay(of: entry, results: MatchStore.index(noOffset)) == "2026-03-09")
        let none = results.filter { $0.assetId != "p1" }
        #expect(DateProposals.photoDay(of: entry, results: MatchStore.index(none)) == nil)
    }

    @Test func strongAndWeakMoves() {
        var j = Journal()
        j.add("before", on: "2026-03-01", photos: ["2026-03-01"])
        // 03-02 is empty. 03-03 has two entries; one has photos from 03-02: strong.
        j.add("late", on: "2026-03-03", photos: ["2026-03-02", "2026-03-02", "2026-03-03"])
        j.add("same", on: "2026-03-03", photos: ["2026-03-03"])
        // 03-05 is empty; the lone entry of 03-06 has photos from 03-05: weak.
        j.add("lone", on: "2026-03-06", photos: ["2026-03-05"])
        j.add("after", on: "2026-03-07", photos: ["2026-03-07"])
        #expect(j.proposals == [
            j.move("late", to: "2026-03-02", strong: true),
            j.move("lone", to: "2026-03-05", strong: false),
        ])
    }

    @Test func neverOntoADayWithAnEntryNorMoreThanOneDay() {
        var j = Journal()
        j.add("x", on: "2026-03-01", photos: ["2026-03-01"])
        // 03-02 has two entries, one with photos from 03-01, which has an entry: no move.
        j.add("a", on: "2026-03-02", photos: ["2026-03-01"])
        j.add("b", on: "2026-03-02", photos: ["2026-03-02"])
        j.add("c", on: "2026-03-03", photos: ["2026-03-03"])
        // 03-05 is empty, but the photos of 03-06 are from 03-04: two days away.
        j.add("d", on: "2026-03-04", photos: ["2026-03-04"])
        j.add("far", on: "2026-03-06", photos: ["2026-03-04"])
        j.add("e", on: "2026-03-07", photos: ["2026-03-07"])
        #expect(j.proposals.isEmpty)
    }

    @Test func whichOneForATwoEntryDayNextToAnEmptyDay() {
        var j = Journal()
        j.add("x", on: "2026-03-01", photos: ["2026-03-01"])
        // 03-02 is empty; 03-03 has two entries without photo evidence.
        j.add("a", on: "2026-03-03")
        j.add("b", on: "2026-03-03", undecided: 1)
        j.add("y", on: "2026-03-04", photos: ["2026-03-04"])
        #expect(j.proposals == [j.which("2026-03-02", ["a", "b"])])

        // The empty day after, when the day before has an entry.
        var k = Journal()
        k.add("x", on: "2026-03-02")
        k.add("a", on: "2026-03-03")
        k.add("b", on: "2026-03-03")
        k.add("y", on: "2026-03-05")
        #expect(k.proposals == [k.which("2026-03-04", ["a", "b"])])

        // Both neighbours empty: the day before is asked (the usual case).
        var m = Journal()
        m.add("a", on: "2026-03-03")
        m.add("b", on: "2026-03-03")
        #expect(m.proposals == [m.which("2026-03-02", ["a", "b"])])

        // One entry has photos from its own day: still asked, the other may belong to 03-02.
        var n = Journal()
        n.add("x", on: "2026-03-01")
        n.add("a", on: "2026-03-03", photos: ["2026-03-03"])
        n.add("b", on: "2026-03-03")
        n.add("y", on: "2026-03-04")
        #expect(n.proposals == [n.which("2026-03-02", ["a", "b"])])

        // Every entry has photos from its own day: nothing to ask.
        var p = Journal()
        p.add("x", on: "2026-03-01")
        p.add("a", on: "2026-03-03", photos: ["2026-03-03"])
        p.add("b", on: "2026-03-03", photos: ["2026-03-03"])
        p.add("y", on: "2026-03-04")
        #expect(p.proposals.isEmpty)
    }

    @Test func oneQuestionPerEmptyDayAndNoneForAMovedDay() {
        // 03-02 is empty between two days with two entries: asked once, for the day after it.
        var j = Journal()
        j.add("x", on: "2026-02-28")
        j.add("a", on: "2026-03-01")
        j.add("b", on: "2026-03-01")
        j.add("c", on: "2026-03-03")
        j.add("d", on: "2026-03-03")
        j.add("y", on: "2026-03-04")
        #expect(j.proposals == [j.which("2026-03-02", ["c", "d"])])

        // A day that a move already fixes gets no question, even with an empty day after.
        var k = Journal()
        k.add("x", on: "2026-03-01")
        k.add("late", on: "2026-03-03", photos: ["2026-03-02"])
        k.add("b", on: "2026-03-03")
        #expect(k.proposals == [k.move("late", to: "2026-03-02", strong: true)])
    }

    @Test func twoMovesOntoOneEmptyDayBecomeAQuestion() {
        var j = Journal()
        j.add("x", on: "2026-03-01", photos: ["2026-03-01"])
        // Both entries of 03-03 have photos from the empty 03-02: one question, no move.
        j.add("a", on: "2026-03-03", photos: ["2026-03-02"])
        j.add("b", on: "2026-03-03", photos: ["2026-03-02"])
        j.add("y", on: "2026-03-04", photos: ["2026-03-04"])
        #expect(j.proposals == [j.which("2026-03-02", ["a", "b"])])
    }

    @Test func dayLabels() {
        #expect(Days.shift("2026-03-01", by: -1) == "2026-02-28")
        #expect(Days.shift("2024-12-31", by: 1) == "2025-01-01")
        #expect(Days.label("2026-12-18") == "Friday, Dec 18, 2026")
        #expect(Days.label("not a day") == "not a day")
    }
}
