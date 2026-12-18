import AppleJournalExport
import Foundation
import OpenJournalCore
import Testing

@testable import MediaMatcher

/// A two-entry export on 2026-12-11: `A_walk` has two dated photos, `B_later` one undated photo.
private func makeExport() throws -> URL {
    let root = tempFolder("oj-export")
    let fm = FileManager.default
    try fm.createDirectory(at: root.appendingPathComponent("Entries"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)
    func item(_ id: String) -> String {
        #"<div class="gridItem assetType_photo" id="\#(id)"><img class="asset_image" src="../Resources/\#(id).jpg"></div>"#
    }
    func page(_ items: [String], title: String) -> String {
        #"<html><body><div class="assetGrid">\#(items.joined())</div><div class="title">\#(title)</div></body></html>"#
    }
    try Data(page([item("P1"), item("P2")], title: "Walk").utf8)
        .write(to: root.appendingPathComponent("Entries/2026-12-11_A_walk.html"))
    try Data(page([item("P3")], title: "Later").utf8)
        .write(to: root.appendingPathComponent("Entries/2026-12-11_B_later.html"))
    try TestPictures.jpeg(seed: 0, width: 1200, height: 900)
        .write(to: root.appendingPathComponent("Resources/P1.jpg"))
    try TestPictures.jpeg(seed: 1, width: 1200, height: 900)
        .write(to: root.appendingPathComponent("Resources/P2.jpg"))
    try TestPictures.jpeg(seed: 1, width: 800, height: 600)
        .write(to: root.appendingPathComponent("Resources/P3.jpg"))
    for (id, date) in [("P1", noon), ("P2", noon.addingTimeInterval(3600))] {
        try Data(#"{"date": \#(date.timeIntervalSinceReferenceDate)}"#.utf8)
            .write(to: root.appendingPathComponent("Resources/\(id).json"))
    }
    return root
}

private let noon = Date(timeIntervalSince1970: 1_796_990_400)  // 2026-12-11T12:00:00Z

private func fakeImmich() -> FakeImmich {
    FakeImmich(
        assets: [
            FakeImmich.asset("I0", at: noon, localDay: "2026-12-11", width: 4000, height: 3000),
            FakeImmich.asset(
                "I1", at: noon.addingTimeInterval(3600), localDay: "2026-12-11", width: 4000,
                height: 3000),
        ],
        thumbnails: [
            "I0": TestPictures.jpeg(seed: 0, width: 320, height: 240),
            "I1": TestPictures.jpeg(seed: 1, width: 320, height: 240),
        ])
}

private func runner(_ immich: FakeImmich, out: URL) -> MatchRunner {
    let matcher = Matcher(
        source: ImmichCandidateSource(client: immich.client),
        comparer: VisionComparer(
            client: immich.client, cache: out.appendingPathComponent("cache"),
            session: immich.session),
        config: MatcherConfig())
    return MatchRunner(matcher: matcher, out: out)
}

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MatchProgress] = []
    func add(_ p: MatchProgress) { lock.withLock { items.append(p) } }
    var all: [MatchProgress] { lock.withLock { items } }
}

@Suite struct MatchStoreTests {
    @Test func matchesFileRoundTrip() throws {
        let out = tempFolder("oj-out")
        let results = [
            MatchResult(
                entryFile: "Entries/2026-01-02.html", assetId: "b", status: .matched,
                immichAssetId: "X", method: .picture, distance: 0.25, note: "no sidecar date"),
            MatchResult(
                entryFile: "Entries/2026-01-01.html", assetId: "z", status: .review,
                candidates: ["A", "B"]),
            MatchResult(entryFile: "Entries/2026-01-01.html", assetId: "a", status: .unmatched),
        ]
        try MatchStore.save(results, out: out)
        // Sorted by entry file; assets keep their order inside an entry.
        #expect(try MatchStore.load(out: out) == [results[1], results[2], results[0]])
        // Written atomically: no temporary file is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["matches.json"])
        // No file yet: nothing to resume.
        #expect(try MatchStore.load(out: tempFolder("oj-out")) == [])
        // A damaged file is an error, never silently replaced.
        let bad = tempFolder("oj-out")
        try Data("[{".utf8).write(to: bad.appendingPathComponent("matches.json"))
        #expect(throws: (any Error).self) { try MatchStore.load(out: bad) }
    }

    @Test func chunksSplitOnlyAtDayBoundaries() {
        func e(_ day: String, _ n: Int) -> ExportEntry {
            ExportEntry(sourceFile: "Entries/\(day)_\(n).html", day: day, title: nil, assets: [])
        }
        let entries = [
            e("2026-01-01", 1), e("2026-01-01", 2), e("2026-01-01", 3), e("2026-01-02", 1),
            e("2026-01-03", 1), e("2026-01-03", 2), e("2026-01-03", 3), e("2026-01-03", 4),
            e("2026-01-04", 1),
        ]
        let parts = MatchRunner.chunks(entries, target: 3)
        #expect(parts.map { $0.map(\.sourceFile) } == [
            ["Entries/2026-01-01_1.html", "Entries/2026-01-01_2.html", "Entries/2026-01-01_3.html"],
            [
                "Entries/2026-01-02_1.html", "Entries/2026-01-03_1.html", "Entries/2026-01-03_2.html",
                "Entries/2026-01-03_3.html", "Entries/2026-01-03_4.html",
            ],
            ["Entries/2026-01-04_1.html"],
        ])
        // Unsorted input: a day is still never split.
        let shuffled = [entries[8], entries[0], entries[4], entries[1], entries[3]]
        for part in MatchRunner.chunks(shuffled, target: 1) {
            #expect(Set(part.map(\.day)).count == 1)
        }
        #expect(MatchRunner.chunks(shuffled, target: 1).flatMap { $0 }.count == 5)
        #expect(MatchRunner.chunks([], target: 40).isEmpty)
    }

    @Test func rerunReusesCacheAndResults() async throws {
        let root = try makeExport()
        let export = try ExportParser.parse(folder: root)
        #expect(export.entries.map(\.sourceFile) == [
            "Entries/2026-12-11_A_walk.html", "Entries/2026-12-11_B_later.html",
        ])
        let out = tempFolder("oj-out")

        // First run: the first entry only.
        let first = fakeImmich()
        let log = ProgressLog()
        let r1 = try await runner(first, out: out).run(
            export, entries: Array(export.entries.prefix(1)), progress: { log.add($0) })
        #expect(r1.map(\.status) == [.matched, .matched])
        #expect(r1.map(\.immichAssetId) == ["I0", "I1"])
        #expect(first.thumbnailRequests.count == 2)
        #expect(log.all.count == 1)
        #expect(log.all.last?.counts.matched == 2)

        // Second run, same out folder, every entry: earlier results stay, cached
        // thumbnails are not fetched again.
        let second = fakeImmich()
        let r2 = try await runner(second, out: out).run(
            export, entries: export.entries, progress: { _ in })
        #expect(Array(r2.prefix(2)) == r1)
        #expect(second.thumbnailRequests.isEmpty)
        // P3 looks like I1, which P2 already holds: it goes to review.
        #expect(r2.count == 3)
        #expect(r2[2].assetId == "P3" && r2[2].status == .review && r2[2].candidates.first == "I1")
        #expect(try MatchStore.load(out: out) == r2)
    }

    @Test func cancelledRunKeepsFinishedChunks() async throws {
        var h = Harness()
        let m = h.asset("m", kind: .multiPinMap, ext: "png")
        let a = h.asset("a")
        let export = ExportParseResult(
            root: h.folder,
            entries: [
                ExportEntry(sourceFile: "Entries/2026-12-10.html", day: "2026-12-10", title: nil, assets: [m]),
                ExportEntry(sourceFile: "Entries/2026-12-11.html", day: dayString, title: nil, assets: [a]),
            ], issues: [])
        // The comparer cancels the run's task, as Ctrl-C does, during the second chunk.
        let cmp = FakeComparer()
        cmp.cancelTaskOnCall = true
        cmp.cancelling = ["I1"]
        let infos = h.infos
        let out = tempFolder("oj-out")
        let runner = MatchRunner(
            matcher: Matcher(source: todaySource([immich("I1")]), comparer: cmp, config: MatcherConfig()),
            out: out, chunkSize: 1,
            probe: { url in
                guard let i = infos[url.lastPathComponent] else { throw MediaProbeError.unreadable("") }
                return i
            })
        let task = Task { try await runner.run(export, entries: export.entries, progress: { _ in }) }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(try MatchStore.load(out: out).map(\.assetId) == ["m"])
    }
}
