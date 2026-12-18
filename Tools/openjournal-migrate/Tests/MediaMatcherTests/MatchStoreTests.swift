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
        try MatchStore.save(MatchFile(config: MatcherConfig(), results: results), out: out)
        // Sorted by entry file; assets keep their order inside an entry.
        #expect(try MatchStore.load(out: out)?.results == [results[1], results[2], results[0]])
        // Written atomically: no temporary file is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["matches.json"])
        // No file yet: nothing to resume.
        #expect(try MatchStore.load(out: tempFolder("oj-out")) == nil)
        // A damaged file is an error, never silently replaced.
        let bad = tempFolder("oj-out")
        try Data("{\"schema\": 1, \"results\": [{".utf8).write(to: bad.appendingPathComponent("matches.json"))
        #expect(throws: (any Error).self) { try MatchStore.load(out: bad) }
    }

    @Test func matchesFileHasSchemaAndHeader() throws {
        let out = tempFolder("oj-out")
        let r = MatchResult(
            entryFile: "Entries/2026-01-01.html", assetId: "a", status: .matched, immichAssetId: "X",
            method: .time, distance: 0.25, timeDiff: 1, file: "Resources/a.heic")
        try MatchStore.save(MatchFile(config: MatcherConfig(), results: [r]), out: out)
        let data = try Data(contentsOf: MatchStore.file(out: out))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["schema"] as? Int == 1)
        #expect(json["matcherVersion"] as? Int == 4 && Matcher.version == 4)
        // No report yet: the key is there, with null.
        #expect(json.keys.contains("reportId") && json["reportId"] is NSNull)
        let config = try #require(json["config"] as? [String: Any])
        #expect(Set(config.keys) == [
            "timeTolerance", "aspectTolerance", "acceptDistance", "reviewDistance",
            "pictureReviewAbove", "dayRadius", "loneTimeAcceptDistance",
        ])
        #expect(config["acceptDistance"] as? Double == 0.62)
        let first = try #require((json["results"] as? [[String: Any]])?.first)
        #expect(first["retry"] as? Bool == false)
        #expect(first["timeDiff"] as? Double == 1)
        #expect(first["file"] as? String == "Resources/a.heic")
        let loaded = try #require(try MatchStore.load(out: out))
        #expect(loaded.results == [r] && loaded.sameRules(MatcherConfig()))
        // An older file (a bare list) loads, but its results are never reused.
        try Data("[]".utf8).write(to: MatchStore.file(out: out))
        let old = try #require(try MatchStore.load(out: out))
        #expect(old.results.isEmpty && !old.sameRules(MatcherConfig()))
    }

    @Test func configChangeRescores() async throws {
        var h = Harness()
        let a = h.asset("a"), u = h.asset("u", date: nil)
        let export = ExportParseResult(
            root: h.folder,
            entries: [ExportEntry(sourceFile: "Entries/2026-12-11.html", day: dayString, title: nil, assets: [a, u])],
            issues: [])
        let infos = h.infos
        let out = tempFolder("oj-out")
        func run(_ config: MatcherConfig, _ cmp: FakeComparer) async throws -> MatchRun {
            let source = todaySource([immich("I1"), immich("I2", at: base.addingTimeInterval(600))])
            let runner = MatchRunner(
                matcher: Matcher(source: source, comparer: cmp, config: config), out: out,
                probe: { url in
                    guard let i = infos[url.lastPathComponent] else { throw MediaProbeError.unreadable("") }
                    return i
                })
            return try await runner.run(export, entries: export.entries, progress: { _ in })
        }
        let table: [String: Float] = ["a.heic|I1": 0.1, "a.heic|I2": 0.9, "u.heic|I1": 0.9, "u.heic|I2": 0.9]
        let r1 = try await run(testConfig(), FakeComparer(table))
        #expect(r1.results.map(\.status) == [.matched, .unmatched] && !r1.rescoredAll)
        // Same rules: the match is reused, the unmatched item is matched again.
        let second = FakeComparer(table)
        let r2 = try await run(testConfig(), second)
        #expect(!r2.rescoredAll && r2.results == r1.results)
        #expect(!second.calls.isEmpty && second.calls.allSatisfy { $0.hasPrefix("u.heic") })
        // Another threshold: nothing is reused, and the file records the new rules.
        var looser = testConfig()
        looser.acceptDistance = 0.4
        let third = FakeComparer(table)
        let r3 = try await run(looser, third)
        #expect(r3.rescoredAll && third.calls.contains("a.heic|I1"))
        let saved = try #require(try MatchStore.load(out: out))
        #expect(saved.config == looser && saved.matcherVersion == Matcher.version)
        // Another matcher version: nothing is reused either.
        var older = saved
        older.matcherVersion = Matcher.version - 1
        try MatchStore.save(older, out: out)
        let fourth = FakeComparer(table)
        let r4 = try await run(looser, fourth)
        #expect(r4.rescoredAll && fourth.calls.contains("a.heic|I1"))
        // An empty export still leaves a matches.json for the report.
        let empty = tempFolder("oj-out")
        let none = try await MatchRunner(
            matcher: Matcher(source: todaySource([]), comparer: FakeComparer(), config: looser), out: empty
        ).run(ExportParseResult(root: h.folder, entries: [], issues: []), entries: [], progress: { _ in })
        let emptyFile = try MatchStore.load(out: empty)
        #expect(none.results.isEmpty && emptyFile != nil)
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
            export, entries: Array(export.entries.prefix(1)), progress: { log.add($0) }
        ).results
        #expect(r1.map(\.status) == [.matched, .matched])
        #expect(r1.map(\.immichAssetId) == ["I0", "I1"])
        #expect(first.thumbnailRequests.count == 2)
        #expect(log.all.count == 1)
        #expect(log.all.last?.counts.matched == 2)

        // Second run, same out folder, every entry: earlier results stay, cached
        // thumbnails are not fetched again.
        let second = fakeImmich()
        let r2 = try await runner(second, out: out).run(
            export, entries: export.entries, progress: { _ in }
        ).results
        #expect(Array(r2.prefix(2)) == r1)
        #expect(second.thumbnailRequests.isEmpty)
        // P3 looks like I1, which P2 already holds: it goes to review.
        #expect(r2.count == 3)
        #expect(r2[2].assetId == "P3" && r2[2].status == .review && r2[2].candidates.first == "I1")
        #expect(try MatchStore.load(out: out)?.results == r2)
    }

    @Test func refusedKeyStopsRunAfterSaving() async throws {
        var h = Harness()
        let a = h.asset("a", date: base.addingTimeInterval(-86400)), b = h.asset("b")
        let export = ExportParseResult(
            root: h.folder,
            entries: [
                ExportEntry(sourceFile: "Entries/2026-12-10.html", day: "2026-12-10", title: nil, assets: [a]),
                ExportEntry(sourceFile: "Entries/2026-12-11.html", day: dayString, title: nil, assets: [b]),
            ], issues: [])
        // The key is revoked during the second chunk.
        let cmp = FakeComparer()
        cmp.refusing = ["I1"]
        let source = FakeSource([
            "2026-12-10": [immich("I0", at: base.addingTimeInterval(-86400))], dayString: [immich("I1")],
        ])
        let infos = h.infos
        let out = tempFolder("oj-out")
        let runner = MatchRunner(
            matcher: Matcher(source: source, comparer: cmp, config: testConfig()), out: out, chunkSize: 1,
            probe: { url in
                guard let i = infos[url.lastPathComponent] else { throw MediaProbeError.unreadable("") }
                return i
            })
        await #expect(throws: ImmichRefusedError.self) {
            _ = try await runner.run(export, entries: export.entries, progress: { _ in })
        }
        // The first chunk is saved; nothing of the refused chunk is.
        let saved = try #require(try MatchStore.load(out: out)).results
        #expect(saved.map(\.assetId) == ["a"] && saved[0].status == .matched)
    }

    @Test func staleSuggestionCleared() async throws {
        var h = Harness()
        // Day 12-10 (chunk 1): a looks like X, c looks like Y, both in the overlap zone.
        // Day 12-11 (chunk 2): b was taken at X's second (matched); d also looks like Y.
        let a = h.asset("a", date: nil), c = h.asset("c", date: nil)
        let b = h.asset("b"), d = h.asset("d", date: nil)
        let export = ExportParseResult(
            root: h.folder,
            entries: [
                ExportEntry(sourceFile: "Entries/2026-12-10.html", day: "2026-12-10", title: nil, assets: [a, c]),
                ExportEntry(sourceFile: "Entries/2026-12-11.html", day: dayString, title: nil, assets: [b, d]),
            ], issues: [])
        let source = FakeSource([dayString: [immich("X"), immich("Y", at: base.addingTimeInterval(1800))]])
        let cmp = FakeComparer([
            "a.heic|X": 0.55, "a.heic|Y": 0.95, "c.heic|X": 0.95, "c.heic|Y": 0.55,
            "b.heic|X": 0.1, "d.heic|X": 0.95, "d.heic|Y": 0.56,
        ])
        let infos = h.infos
        let out = tempFolder("oj-out")
        let runner = MatchRunner(
            matcher: Matcher(source: source, comparer: cmp, config: MatcherConfig()), out: out, chunkSize: 1,
            probe: { url in
                guard let i = infos[url.lastPathComponent] else { throw MediaProbeError.unreadable("") }
                return i
            })
        let run = try await runner.run(export, entries: export.entries, progress: { _ in })
        let saved = try #require(try MatchStore.load(out: out)).results
        #expect(saved == run.results)
        let byId = Dictionary(uniqueKeysWithValues: saved.map { ($0.assetId, $0) })
        #expect(byId["b"]?.status == .matched && byId["b"]?.immichAssetId == "X")
        // X is held by b (a later chunk), Y was suggested to two items: nothing is pre-selected.
        #expect(byId["a"]?.status == .review && byId["a"]?.candidates.first == "X")
        #expect(byId["a"]?.suggested == nil && byId["a"]?.immichLocalDateTime == nil)
        #expect(byId["c"]?.status == .review && byId["c"]?.suggested == nil)
        #expect(byId["c"]?.immichLocalDateTime == nil && byId["d"]?.immichLocalDateTime == nil)
        #expect(byId["d"]?.status == .review && byId["d"]?.suggested == nil)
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
        #expect(try MatchStore.load(out: out)?.results.map(\.assetId) == ["m"])
    }
}
