import AppleJournalExport
import Foundation
import OpenJournalCore
import Testing

@testable import MediaMatcher

// MARK: Fakes

final class FakeSource: CandidateSource, @unchecked Sendable {
    private let lock = NSLock()
    private var byDay: [String: [ImmichAsset]]
    private(set) var calls: [String] = []
    var failingDays: Set<String> = []
    var cancellingDays: Set<String> = []
    /// Answers as Immich does for a wrong key.
    var refusingDays: Set<String> = []
    init(_ byDay: [String: [ImmichAsset]]) { self.byDay = byDay }
    func assets(day: String) async throws -> [ImmichAsset] {
        lock.withLock { calls.append(day) }
        if failingDays.contains(day) { throw URLError(.badServerResponse) }
        if refusingDays.contains(day) { throw ImmichError.unauthorized }
        if cancellingDays.contains(day) { throw URLError(.cancelled) }
        return byDay[day] ?? []
    }
}

final class FakeComparer: PictureComparer, @unchecked Sendable {
    private let lock = NSLock()
    /// Distance by Immich asset id; optional override by "file|id".
    var table: [String: Float]
    var failing: Set<String> = []
    /// Throws `VisionComparerError.thumbnailMissing` for these ids (Immich answered 404).
    var missing: Set<String> = []
    /// Throws `URLError(.cancelled)` for these ids.
    var cancelling: Set<String> = []
    /// Throws `VisionComparerError.http(403)` for these ids, as for a key without asset.view.
    var refusing: Set<String> = []
    /// Cancels the calling task on the first call, then answers normally.
    var cancelTaskOnCall = false
    private(set) var calls: [String] = []
    private(set) var prepared: [[String]] = []
    init(_ table: [String: Float] = [:]) { self.table = table }
    func prepare(exportFile: URL, immichAssetIds: [String]) async {
        lock.withLock { prepared.append(immichAssetIds) }
    }
    func distance(exportFile: URL, immichAssetId: String) async throws -> Float {
        lock.withLock { calls.append("\(exportFile.lastPathComponent)|\(immichAssetId)") }
        if cancelTaskOnCall { withUnsafeCurrentTask { $0?.cancel() } }
        if failing.contains(immichAssetId) { throw URLError(.fileDoesNotExist) }
        if missing.contains(immichAssetId) { throw VisionComparerError.thumbnailMissing }
        if refusing.contains(immichAssetId) { throw VisionComparerError.http(403) }
        if cancelling.contains(immichAssetId) { throw URLError(.cancelled) }
        return table["\(exportFile.lastPathComponent)|\(immichAssetId)"] ?? table[immichAssetId]
            ?? 0.1
    }
}

let base = Date(timeIntervalSince1970: 1_796_990_400)  // 2026-12-11T12:00:00Z
let dayString = "2026-12-11"

func immich(
    _ id: String, at date: Date = base, type: String = "IMAGE", w: Int = 4000, h: Int = 3000,
    duration: Int? = nil, trashed: Bool = false, noSize: Bool = false, motion: String? = nil,
    local: String? = nil
) -> ImmichAsset {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var json: [String: Any] = [
        "id": id, "type": type, "localDateTime": local ?? f.string(from: date),
        "fileCreatedAt": f.string(from: date), "checksum": "x", "width": w, "height": h,
        "isTrashed": trashed,
    ]
    if let duration { json["duration"] = duration }
    if noSize { json["width"] = nil; json["height"] = nil }
    if let motion { json["livePhotoVideoId"] = motion }
    let data = try! JSONSerialization.data(withJSONObject: json)
    return try! JSONDecoder().decode(ImmichAsset.self, from: data)
}

struct Harness {
    let folder: URL
    var infos: [String: MediaInfo] = [:]
    init() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "matcher-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Creates the file and returns an asset. `bytes` decides the file hash.
    mutating func asset(
        _ id: String, kind: AssetKind = .photo, date: Date? = base, ext: String = "heic",
        bytes: String? = nil, info: MediaInfo? = nil, create: Bool = true
    ) -> ExportAsset {
        let name = "\(id).\(ext)"
        if create { try! Data((bytes ?? id).utf8).write(to: folder.appendingPathComponent(name)) }
        infos[name] =
            info ?? MediaInfo(isVideo: kind == .video, width: 4000, height: 3000, duration: kind == .video ? 10 : nil)
        return ExportAsset(
            id: id, kind: kind, file: name, sidecar: date.map { Sidecar(date: $0) })
    }

    func entry(_ assets: [ExportAsset]) -> ExportEntry { entry("2026-12-11.html", assets) }
    func entry(_ file: String, _ assets: [ExportAsset]) -> ExportEntry {
        ExportEntry(sourceFile: file, day: dayString, title: nil, assets: assets)
    }

    func run(
        _ entries: [ExportEntry], source: FakeSource, comparer: FakeComparer,
        already: [String: MatchResult] = [:], config: MatcherConfig = testConfig(),
        session: MatchSession = MatchSession()
    ) async throws -> [MatchResult] {
        let infos = self.infos
        return try await Matcher(source: source, comparer: comparer, config: config).match(
            entries, exportFolder: folder,
            probe: { url in
                guard let i = infos[url.lastPathComponent] else {
                    throw MediaProbeError.unreadable(url.lastPathComponent)
                }
                return i
            }, already: already, session: session)
    }
}

/// Pins the thresholds the fake distances were written for, so tests do not follow the tuned defaults.
func testConfig() -> MatcherConfig {
    var c = MatcherConfig()
    c.acceptDistance = 0.35
    c.reviewDistance = 0.6
    return c
}

func todaySource(_ a: [ImmichAsset]) -> FakeSource { FakeSource([dayString: a]) }

// MARK: Tests

@Suite struct MatcherTests {
    @Test func defaultsAreTuned() {
        let c = MatcherConfig()
        #expect(c.acceptDistance == 0.62)
        #expect(c.reviewDistance == 0.85)
        #expect(c.pictureReviewAbove == 0.50)
        #expect(c.timeTolerance == 2)
        #expect(c.aspectTolerance == 0.03)
        #expect(c.dayRadius == 1)
        #expect(c.loneTimeAcceptDistance == 0.75)
        #expect(Matcher.version == 4)
    }

    @Test func loneTimeMatchAboveLoneLimitGoesToReview() async throws {
        var h = Harness()
        let a = h.asset("a")
        let local = "2026-12-11T09:00:00.000Z"
        func run(_ d: Float, at date: Date = base) async throws -> MatchResult {
            try await h.run(
                [h.entry([a])], source: todaySource([immich("I1", at: date, local: local)]),
                comparer: FakeComparer(["I1": d]), config: MatcherConfig())[0]
        }
        // Up to 0.75: linked automatically, as before.
        let ok = try await run(0.70)
        #expect(ok.status == .matched && ok.immichAssetId == "I1" && ok.method == .time)
        #expect(ok.suggested == nil && ok.immichLocalDateTime == local)
        let edge = try await run(0.75)
        #expect(edge.status == .matched)
        // 0.75 to 0.85: review, with the time candidate pre-selected.
        let mid = try await run(0.80)
        #expect(mid.status == .review && mid.immichAssetId == nil && mid.method == nil)
        #expect(mid.candidates == ["I1"] && mid.suggested == "I1")
        #expect(mid.distance == 0.80 && mid.timeDiff == 0)
        #expect(mid.immichLocalDateTime == local)
        // Above 0.85: review without a suggestion, as before.
        let far = try await run(0.90)
        #expect(far.status == .review && far.candidates == ["I1"] && far.suggested == nil)
        #expect(far.immichLocalDateTime == nil)
        // The same for a capture time shifted by whole hours, with a note.
        let shifted = try await run(0.80, at: base.addingTimeInterval(3 * 3600))
        #expect(shifted.status == .review && shifted.suggested == "I1")
        #expect(shifted.note == "shifted time" && shifted.timeDiff == 3 * 3600)
        let shiftedOk = try await run(0.70, at: base.addingTimeInterval(3 * 3600))
        #expect(shiftedOk.status == .matched && shiftedOk.method == .timeShifted)
    }

    @Test func immichLocalDateTimeIsStored() async throws {
        var h = Harness()
        // A matched by time, b matched by picture, c in review with a suggestion, d in review
        // without one, e unmatched.
        let a = h.asset("a"), b = h.asset("b", date: nil), c = h.asset("c", date: nil)
        let d = h.asset("d", date: nil), e = h.asset("e", date: nil)
        let src = todaySource([
            immich("T", local: "2026-12-11T23:30:00.000Z"),
            immich("P", at: base.addingTimeInterval(600), local: "2026-12-10T22:10:00.000Z"),
            immich("S", at: base.addingTimeInterval(1200), local: "2026-12-11T01:20:00.000Z"),
            immich("R1", at: base.addingTimeInterval(1800), local: "2026-12-11T02:00:00.000Z"),
            immich("R2", at: base.addingTimeInterval(2400), local: "2026-12-11T03:00:00.000Z"),
        ])
        let cmp = FakeComparer([
            "a.heic|T": 0.3,
            "b.heic|P": 0.3, "b.heic|S": 0.95, "b.heic|R1": 0.95, "b.heic|R2": 0.95, "b.heic|T": 0.95,
            "c.heic|S": 0.55, "c.heic|P": 0.95, "c.heic|R1": 0.95, "c.heic|R2": 0.95, "c.heic|T": 0.95,
            "d.heic|R1": 0.4, "d.heic|R2": 0.42, "d.heic|P": 0.95, "d.heic|S": 0.95, "d.heic|T": 0.95,
            "e.heic|T": 0.99, "e.heic|P": 0.99, "e.heic|S": 0.99, "e.heic|R1": 0.99, "e.heic|R2": 0.99,
        ])
        let r = try await h.run(
            [h.entry([a, b, c, d, e])], source: src, comparer: cmp, config: MatcherConfig())
        #expect(r.map(\.status) == [.matched, .matched, .review, .review, .unmatched])
        #expect(r[0].immichLocalDateTime == "2026-12-11T23:30:00.000Z")
        #expect(r[1].immichLocalDateTime == "2026-12-10T22:10:00.000Z")
        #expect(r[2].suggested == "S" && r[2].immichLocalDateTime == "2026-12-11T01:20:00.000Z")
        #expect(r[3].suggested == nil && r[3].immichLocalDateTime == nil)
        #expect(r[4].immichLocalDateTime == nil)
        // Saved and read back with the result.
        let out = tempFolder("oj-out")
        try MatchStore.save(MatchFile(config: MatcherConfig(), results: r), out: out)
        #expect(try MatchStore.load(out: out)?.results == r)
    }

    @Test func exactTimeIsMatched() async throws {
        var h = Harness()
        let a = h.asset("a")
        let cmp = FakeComparer()
        let r = try await h.run([h.entry([a])], source: todaySource([immich("I1")]), comparer: cmp)
        #expect(r.count == 1)
        #expect(r[0].status == .matched)
        #expect(r[0].immichAssetId == "I1")
        #expect(r[0].method == .time)
        #expect(r[0].candidates.isEmpty)
        #expect(cmp.calls.count == 1)
    }

    @Test func timeToleranceIsTwoSeconds() async throws {
        var h = Harness()
        let a = h.asset("a"), b = h.asset("b")
        let src = todaySource([
            immich("In", at: base.addingTimeInterval(2)),
        ])
        let r1 = try await h.run([h.entry([a])], source: src, comparer: FakeComparer())
        #expect(r1[0].status == .matched && r1[0].method == .time)

        let far = todaySource([immich("If", at: base.addingTimeInterval(2.5))])
        let cmp = FakeComparer(["If": 0.9])
        let r2 = try await h.run([h.entry([b])], source: far, comparer: cmp)
        #expect(r2[0].status == .unmatched)  // not a time match; picture is too different
        #expect(cmp.calls.count == 1)
    }

    @Test func burstNeedsPictureOrReview() async throws {
        var h = Harness()
        let a = h.asset("a")
        let src = { todaySource([immich("I1", at: base), immich("I2", at: base.addingTimeInterval(0.5)), immich("I3", at: base.addingTimeInterval(1))]) }
        // Clear winner.
        let r1 = try await h.run([h.entry([a])], source: src(), comparer: FakeComparer(["I1": 0.5, "I2": 0.1, "I3": 0.4]))
        #expect(r1[0].status == .matched && r1[0].method == .timeAndPicture)
        #expect(r1[0].immichAssetId == "I2")
        #expect(r1[0].distance == 0.1)
        // The other candidates it saw are kept, for a "wrong match" correction.
        #expect(r1[0].candidates == ["I3", "I1"])
        // Too close to the second.
        let r2 = try await h.run([h.entry([a])], source: src(), comparer: FakeComparer(["I1": 0.10, "I2": 0.13, "I3": 0.9]))
        #expect(r2[0].status == .review)
        #expect(r2[0].candidates == ["I1", "I2", "I3"])
        // Best too far.
        let r3 = try await h.run([h.entry([a])], source: src(), comparer: FakeComparer(["I1": 0.5, "I2": 0.7, "I3": 0.9]))
        #expect(r3[0].status == .review)
        #expect(r3[0].candidates.first == "I1")
    }

    @Test func noDateUsesDayAndPicture() async throws {
        var h = Harness()
        let a = h.asset("a", date: nil)
        let src = FakeSource([
            "2026-12-10": [immich("I0", at: base.addingTimeInterval(-86400))],
            dayString: [immich("I1"), immich("I2")],
        ])
        let r = try await h.run([h.entry([a])], source: src, comparer: FakeComparer(["I0": 0.8, "I1": 0.9, "I2": 0.1]))
        #expect(r[0].status == .matched && r[0].method == .picture)
        #expect(r[0].immichAssetId == "I2")
        #expect(r[0].note == "no sidecar date")
        #expect(Set(src.calls) == ["2026-12-10", "2026-12-11", "2026-12-12"])
    }

    @Test func weakSimilarityIsUnmatched() async throws {
        var h = Harness()
        let a = h.asset("a", date: nil), b = h.asset("b", date: nil)
        let weak = try await h.run([h.entry([a])], source: todaySource([immich("I1")]), comparer: FakeComparer(["I1": 0.8]))
        #expect(weak[0].status == .unmatched)
        #expect(weak[0].immichAssetId == nil)
        let mid = try await h.run([h.entry([b])], source: todaySource([immich("I1")]), comparer: FakeComparer(["I1": 0.5]))
        #expect(mid[0].status == .review)
        #expect(mid[0].candidates == ["I1"])
    }

    @Test func aspectAcceptsRotation() async throws {
        var h = Harness()
        let a = h.asset("a", info: MediaInfo(isVideo: false, width: 3000, height: 4000, duration: nil))
        let rotated = immich("I1", w: 4000, h: 3000)
        let r = try await h.run([h.entry([a])], source: todaySource([rotated]), comparer: FakeComparer())
        #expect(r[0].status == .matched)
        // A different shape never matches; at the same second it is offered for review.
        let b = h.asset("b")
        let square = immich("I2", w: 3000, h: 3000)
        let r2 = try await h.run([h.entry([b])], source: todaySource([square]), comparer: FakeComparer(["I2": 0]))
        #expect(r2[0].status == .review && r2[0].candidates == ["I2"] && r2[0].note == "edited copy?")
        let c = h.asset("c", date: nil)
        let r3 = try await h.run([h.entry([c])], source: todaySource([square]), comparer: FakeComparer(["I2": 0]))
        #expect(r3[0].status == .unmatched)
    }

    @Test func videoDurationMustAgree() async throws {
        var h = Harness()
        let v = h.asset("v", kind: .video, ext: "mov", info: MediaInfo(isVideo: true, width: 4000, height: 3000, duration: 10.4))
        let ok = try await h.run([h.entry([v])], source: todaySource([immich("V1", type: "VIDEO", duration: 11000)]), comparer: FakeComparer())
        #expect(ok[0].status == .matched)
        let bad = try await h.run([h.entry([v])], source: todaySource([immich("V2", type: "VIDEO", duration: 20000)]), comparer: FakeComparer(["V2": 0]))
        #expect(bad[0].status == .review && bad[0].note == "edited copy?")
    }

    @Test func immichDurationIsMilliseconds() async throws {
        var h = Harness()
        let v = h.asset("v", kind: .video, ext: "mov", info: MediaInfo(isVideo: true, width: 4000, height: 3000, duration: 1.4))
        let ok = try await h.run([h.entry([v])], source: todaySource([immich("V1", type: "VIDEO", duration: 1365)]), comparer: FakeComparer())
        #expect(ok[0].status == .matched)
        let bad = try await h.run([h.entry([v])], source: todaySource([immich("V2", type: "VIDEO", duration: 4352)]), comparer: FakeComparer(["V2": 0]))
        #expect(bad[0].status == .review && bad[0].note == "edited copy?")
    }

    @Test func typeMustAgree() async throws {
        var h = Harness()
        let a = h.asset("a")
        let r = try await h.run([h.entry([a])], source: todaySource([immich("V1", type: "VIDEO")]), comparer: FakeComparer(["V1": 0]))
        #expect(r[0].status == .unmatched)
        let tp = h.asset("tp", kind: .thirdPartyMedia, ext: "mov", info: MediaInfo(isVideo: true, width: 4000, height: 3000, duration: 5))
        let r2 = try await h.run([h.entry([tp])], source: todaySource([immich("V1", type: "VIDEO", duration: 5000)]), comparer: FakeComparer())
        #expect(r2[0].status == .matched && r2[0].immichAssetId == "V1")
    }

    @Test func oneAssetOneMatch() async throws {
        var h = Harness()
        let a = h.asset("a", date: base.addingTimeInterval(0.2))
        let b = h.asset("b", date: base.addingTimeInterval(1.5))
        let src = todaySource([immich("I1")])
        let r = try await h.run([h.entry([a, b])], source: src, comparer: FakeComparer())
        #expect(r[0].status == .matched && r[0].immichAssetId == "I1")
        #expect(r[1].status == .review)
        #expect(r[1].immichAssetId == nil)
        #expect(r[1].candidates == ["I1"])
    }

    @Test func identicalFilesMayShareAnAsset() async throws {
        var h = Harness()
        let a = h.asset("a", bytes: "same"), b = h.asset("b", bytes: "same")
        let r = try await h.run([h.entry([a, b])], source: todaySource([immich("I1")]), comparer: FakeComparer())
        #expect(r.map(\.status) == [.matched, .matched])
        #expect(r.map(\.immichAssetId) == ["I1", "I1"])
    }

    @Test func nonMatchableKindsAreSkipped() async throws {
        var h = Harness()
        let m = h.asset("m", kind: .multiPinMap, ext: "png")
        let pdf = h.asset("p", kind: .thirdPartyMedia, ext: "pdf")
        let src = todaySource([immich("I1")])
        let cmp = FakeComparer()
        let r = try await h.run([h.entry([m, pdf])], source: src, comparer: cmp)
        #expect(r.map(\.status) == [.skipped, .skipped])
        #expect(src.calls.isEmpty && cmp.calls.isEmpty)
    }

    @Test func missingFileIsUnmatched() async throws {
        var h = Harness()
        let a = h.asset("a", create: false)
        let r = try await h.run([h.entry([a])], source: todaySource([immich("I1")]), comparer: FakeComparer())
        #expect(r[0].status == .unmatched)
        #expect(r[0].note == "missing file")
        // The file can come back: a rerun tries again.
        #expect(r[0].retry)
    }

    @Test func probeFailureIsUnmatched() async throws {
        var h = Harness()
        let a = h.asset("a")
        h.infos.removeAll()
        let r = try await h.run([h.entry([a])], source: todaySource([immich("I1")]), comparer: FakeComparer())
        #expect(r[0].status == .unmatched)
        #expect(r[0].note?.hasPrefix("probe failed: ") == true)
        #expect(r[0].retry)
    }

    @Test func previousResultsAreReused() async throws {
        var h = Harness()
        let a = h.asset("a"), b = h.asset("b"), c = h.asset("c")
        let file = "2026-12-11.html"
        func prev(_ id: String, _ s: MatchStatus) -> MatchResult {
            MatchResult(entryFile: file, assetId: id, status: s, immichAssetId: s == .matched ? "OLD" : nil, method: s == .matched ? .picture : nil, candidates: s == .review ? ["Z"] : [])
        }
        let already = [
            Matcher.key(entryFile: file, assetId: "a"): prev("a", .matched),
            Matcher.key(entryFile: file, assetId: "b"): prev("b", .review),
            Matcher.key(entryFile: file, assetId: "c"): prev("c", .unmatched),
        ]
        let src = todaySource([immich("I1")])
        let cmp = FakeComparer()
        let r = try await h.run([h.entry([a, b, c])], source: src, comparer: cmp, already: already)
        #expect(Array(r.prefix(2)) == [prev("a", .matched), prev("b", .review)])
        // Only the unmatched item is matched again.
        #expect(r[2].status == .matched && r[2].immichAssetId == "I1")
        #expect(cmp.calls == ["c.heic|I1"])
    }

    @Test func unmatchedIsRescored() async throws {
        var h = Harness()
        let a = h.asset("a")
        let key = Matcher.key(entryFile: "2026-12-11.html", assetId: "a")
        // Immich had nothing for it last time; the photo was uploaded since.
        let before = MatchResult(entryFile: "2026-12-11.html", assetId: "a", status: .unmatched, file: "a.heic")
        let src = todaySource([immich("New")])
        let r = try await h.run([h.entry([a])], source: src, comparer: FakeComparer(), already: [key: before])
        #expect(!src.calls.isEmpty)
        #expect(r[0].status == .matched && r[0].immichAssetId == "New")
    }

    @Test func filtersRunBeforeComparison() async throws {
        var h = Harness()
        let a = h.asset("a", date: nil)
        let src = todaySource([
            immich("Vid", type: "VIDEO"), immich("Sq", w: 3000, h: 3000),
            immich("Tr", trashed: true), immich("Ok"),
        ])
        let cmp = FakeComparer(["Ok": 0.1])
        let r = try await h.run([h.entry([a])], source: src, comparer: cmp)
        #expect(cmp.calls == ["a.heic|Ok"])
        #expect(r[0].immichAssetId == "Ok")
    }

    @Test func trashedAssetsIgnored() async throws {
        var h = Harness()
        let a = h.asset("a")
        let r = try await h.run([h.entry([a])], source: todaySource([immich("T", trashed: true)]), comparer: FakeComparer(["T": 0]))
        #expect(r[0].status == .unmatched)
    }

    @Test func eachPairComparedOnce() async throws {
        var h = Harness()
        let a = h.asset("a", date: nil)
        let e1 = h.entry("2026-12-11.html", [a]), e2 = h.entry("2026-12-11b.html", [a])
        let cmp = FakeComparer(["I1": 0.1, "I2": 0.9])
        _ = try await h.run([e1, e2], source: todaySource([immich("I1"), immich("I2")]), comparer: cmp)
        #expect(cmp.calls.count == 2)
    }

    @Test func sourceCalledOncePerDay() async throws {
        var h = Harness()
        let a = h.asset("a"), b = h.asset("b", date: base.addingTimeInterval(60))
        let src = todaySource([immich("I1"), immich("I2", at: base.addingTimeInterval(60))])
        _ = try await h.run([h.entry([a]), h.entry("2026-12-11b.html", [b])], source: src, comparer: FakeComparer())
        #expect(src.calls.sorted() == ["2026-12-10", "2026-12-11", "2026-12-12"])
    }

    @Test func resultOrderFollowsEntries() async throws {
        var h = Harness()
        let a = h.asset("a"), b = h.asset("b", kind: .link, ext: "png"), c = h.asset("c", date: base.addingTimeInterval(30))
        let src = todaySource([immich("I1"), immich("I3", at: base.addingTimeInterval(30))])
        let r = try await h.run([h.entry([a, b]), h.entry("2026-12-11b.html", [c])], source: src, comparer: FakeComparer())
        #expect(r.map(\.assetId) == ["a", "b", "c"])
        #expect(r.map(\.status) == [.matched, .skipped, .matched])
    }

    @Test func comparerFailureDoesNotStopRun() async throws {
        var h = Harness()
        let a = h.asset("a", date: nil), b = h.asset("b", date: nil), c = h.asset("c")
        let src = todaySource([immich("I1"), immich("I2")])
        let cmp = FakeComparer(["I2": 0.2])
        cmp.failing = ["I1"]
        let r = try await h.run([h.entry([a, b, c])], source: src, comparer: cmp)
        #expect(r.count == 3)
        // I1 failed, I2 scored: never matched, reviewed with the scored candidate first.
        #expect(r[0].status == .review && r[0].candidates == ["I2", "I1"] && r[0].note == "compare failed")
        #expect(r[2].status == .review && r[2].candidates == ["I2", "I1"] && r[2].note == "compare failed")
        // Failed results are retried on resume.
        let key = Matcher.key(entryFile: "2026-12-11.html", assetId: "a")
        let again = try await h.run([h.entry([a])], source: todaySource([immich("I1"), immich("I2")]), comparer: FakeComparer(["I2": 0.2]), already: [key: r[0]])
        #expect(again[0].status == .matched && again[0].immichAssetId == "I1")
    }

    @Test func dayFetchFailureIsNeverMatched() async throws {
        var h = Harness()
        let a = h.asset("a")
        let src = todaySource([immich("I1")])
        src.failingDays = ["2026-12-12"]
        let r = try await h.run([h.entry([a])], source: src, comparer: FakeComparer())
        #expect(r[0].status == .review && r[0].note == "candidates failed")
    }

    @Test func lateEveningPhotoIsFound() async throws {
        var h = Harness()
        // 23:30 local on 12-11 in Sao Paulo is 02:30Z on 12-12; the source keys by local day.
        let late = Date(timeIntervalSince1970: 1_797_042_600)  // 2026-12-12T02:30:00Z
        let a = h.asset("a", date: late)
        let src = FakeSource(["2026-12-11": [immich("I1", at: late)]])
        let r = try await h.run([h.entry([a])], source: src, comparer: FakeComparer())
        #expect(r[0].status == .matched && r[0].immichAssetId == "I1")
        #expect(Set(src.calls) == ["2026-12-11", "2026-12-12", "2026-12-13"])
    }

    @Test func unknownSizeDoesNotCauseTimeMatch() async throws {
        var h = Harness()
        let a = h.asset("a", date: base.addingTimeInterval(1.5))
        let src = todaySource([immich("T", noSize: true), immich("O", at: base.addingTimeInterval(1.0))])
        let r = try await h.run([h.entry([a])], source: src, comparer: FakeComparer(["T": 0.1, "O": 0.9]))
        #expect(r[0].status == .matched && r[0].immichAssetId == "T" && r[0].method == .timeAndPicture)
    }

    @Test func pictureTieGoesToReview() async throws {
        var h = Harness()
        let a = h.asset("a", date: nil)
        let r = try await h.run([h.entry([a])], source: todaySource([immich("I1"), immich("I2")]), comparer: FakeComparer(["I1": 0.10, "I2": 0.13]))
        #expect(r[0].status == .review)
        #expect(r[0].candidates == ["I1", "I2"])
    }

    @Test func singleTimeMatchIsPictureChecked() async throws {
        var h = Harness()
        let a = h.asset("a")
        let ok = try await h.run([h.entry([a])], source: todaySource([immich("I1")]), comparer: FakeComparer(["I1": 0.3]))
        #expect(ok[0].status == .matched && ok[0].method == .time && ok[0].distance == 0.3)
        let bad = try await h.run([h.entry([a])], source: todaySource([immich("I1")]), comparer: FakeComparer(["I1": 0.8]))
        #expect(bad[0].status == .review && bad[0].candidates == ["I1"])
    }

    @Test func fullClashTieGoesToReview() async throws {
        var h = Harness()
        let a = h.asset("a", date: base.addingTimeInterval(1)), b = h.asset("b", date: base.addingTimeInterval(-1))
        let r = try await h.run([h.entry([a, b])], source: todaySource([immich("I1")]), comparer: FakeComparer())
        #expect(r.map(\.status) == [.review, .review])
    }

    @Test func entryDayCandidatesComeFirstWithoutDate() async throws {
        var h = Harness()
        let a = h.asset("a", date: nil)
        let src = FakeSource([
            "2026-12-10": [immich("N", at: base.addingTimeInterval(-86400))],
            dayString: [immich("E")],
        ])
        let cmp = FakeComparer()
        _ = try await h.run([h.entry([a])], source: src, comparer: cmp)
        #expect(cmp.calls.first == "a.heic|E")
    }

    @Test func croppedCopyOffersTimeOriginal() async throws {
        var h = Harness()
        // A 1:1 crop in the journal. Immich holds the 4:3 original at the same second, and a
        // square shot of the same table 5 minutes later that looks alike.
        let a = h.asset("a", info: MediaInfo(isVideo: false, width: 3000, height: 3000, duration: nil))
        let src = todaySource([immich("Orig"), immich("Other", at: base.addingTimeInterval(300), w: 3000, h: 3000)])
        let cmp = FakeComparer(["Orig": 0.7, "Other": 0.1])
        let r = try await h.run([h.entry([a])], source: src, comparer: cmp)
        // Never automatic: review, with the time original first.
        #expect(r[0].status == .review && r[0].immichAssetId == nil)
        #expect(r[0].candidates == ["Orig", "Other"])
        #expect(r[0].note == "edited copy?" && !r[0].retry)
        #expect(r[0].timeDiff == 0)
        // A trimmed video: the original at the same second is longer.
        let v = h.asset("v", kind: .video, ext: "mov", info: MediaInfo(isVideo: true, width: 4000, height: 3000, duration: 4))
        let full = todaySource([immich("Full", type: "VIDEO", duration: 20000)])
        let r2 = try await h.run([h.entry([v])], source: full, comparer: FakeComparer(["Full": 0.2]))
        #expect(r2[0].status == .review && r2[0].candidates == ["Full"] && r2[0].note == "edited copy?")
        // A time candidate that passes every filter behaves as before; the edited one is
        // offered after it, for a correction.
        let b = h.asset("b")
        let both = todaySource([immich("Same"), immich("Crop", w: 3000, h: 3000)])
        let r3 = try await h.run([h.entry([b])], source: both, comparer: FakeComparer(["Same": 0.2, "Crop": 0.3]))
        #expect(r3[0].status == .matched && r3[0].immichAssetId == "Same" && r3[0].method == .time)
        #expect(r3[0].candidates == ["Crop"])
        // Trashed assets, other types and live-photo motion parts are never time candidates.
        let c = h.asset("c")
        let others = todaySource([immich("T", w: 3000, h: 3000, trashed: true), immich("V", type: "VIDEO")])
        let r4 = try await h.run([h.entry([c])], source: others, comparer: FakeComparer(["T": 0, "V": 0]))
        #expect(r4[0].status == .unmatched)
    }

    @Test func liveMotionVideoIsDropped() async throws {
        var h = Harness()
        let v = h.asset("v", kind: .video, ext: "mov", info: MediaInfo(isVideo: true, width: 4000, height: 3000, duration: 3))
        let src = todaySource([immich("P", motion: "M"), immich("M", type: "VIDEO", duration: 3000)])
        let cmp = FakeComparer(["M": 0])
        let r = try await h.run([h.entry([v])], source: src, comparer: cmp)
        #expect(r[0].status == .unmatched)
        #expect(cmp.calls.isEmpty)
    }
}

// MARK: Failures, cancellation, sessions

@Suite struct MatcherFailureTests {
    @Test func failedComparisonKeepsCandidateInReview() async throws {
        var h = Harness()
        // Picture path: the failed candidate follows the scored one.
        let a = h.asset("a", date: nil)
        let cmp = FakeComparer(["I2": 0.1])
        cmp.failing = ["I1"]
        let r = try await h.run([h.entry([a])], source: todaySource([immich("I1"), immich("I2")]), comparer: cmp)
        #expect(r[0].status == .review && r[0].candidates == ["I2", "I1"] && r[0].note == "compare failed")
        // Nothing scored: still review, with the failed candidates.
        let b = h.asset("b", date: nil)
        let cmp2 = FakeComparer()
        cmp2.failing = ["I1", "I2"]
        let r2 = try await h.run([h.entry([b])], source: todaySource([immich("I1"), immich("I2")]), comparer: cmp2)
        #expect(r2[0].status == .review && r2[0].candidates == ["I1", "I2"] && r2[0].note == "compare failed")
        // Burst where every comparison fails.
        let c = h.asset("c")
        let cmp3 = FakeComparer()
        cmp3.failing = ["B1", "B2"]
        let burst = todaySource([immich("B1"), immich("B2", at: base.addingTimeInterval(1))])
        let r3 = try await h.run([h.entry([c])], source: burst, comparer: cmp3)
        #expect(r3[0].status == .review && r3[0].candidates == ["B1", "B2"] && r3[0].note == "compare failed")
        // A scored candidate too far away does not hide a failed one.
        let d = h.asset("d", date: nil)
        let cmp4 = FakeComparer(["I2": 0.9])
        cmp4.failing = ["I1"]
        let r4 = try await h.run([h.entry([d])], source: todaySource([immich("I1"), immich("I2")]), comparer: cmp4)
        #expect(r4[0].status == .review && r4[0].candidates == ["I1"])
    }

    @Test func loneTimeMatchCompareFailureGoesToReview() async throws {
        var h = Harness()
        let a = h.asset("a")
        let cmp = FakeComparer()
        cmp.failing = ["I1"]
        let r = try await h.run([h.entry([a])], source: todaySource([immich("I1")]), comparer: cmp)
        #expect(r[0].status == .review)
        #expect(r[0].candidates == ["I1"])
        #expect(r[0].immichAssetId == nil)
        #expect(r[0].note == "compare failed")
    }

    @Test func cancellationStopsRun() async throws {
        var h = Harness()
        let a = h.asset("a"), b = h.asset("b", date: base.addingTimeInterval(60))
        let h2 = h
        // In a cancelled task, URLError.cancelled is cancellation, not a failed comparison.
        let cmp = FakeComparer()
        cmp.cancelTaskOnCall = true
        cmp.cancelling = ["I1"]
        let cancelled = Task {
            try await h2.run([h2.entry([a])], source: todaySource([immich("I1")]), comparer: cmp)
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        // A cancelled task stops before the next asset.
        let cmp2 = FakeComparer()
        cmp2.cancelTaskOnCall = true
        let two = todaySource([immich("I1"), immich("I2", at: base.addingTimeInterval(60))])
        let task = Task {
            try await h2.run([h2.entry([a, b])], source: two, comparer: cmp2)
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(cmp2.calls == ["a.heic|I1"])
    }

    @Test func spuriousCancelledURLErrorIsNotCancellation() async throws {
        var h = Harness()
        let a = h.asset("a")
        // The task is not cancelled: URLError.cancelled is an ordinary failure of this asset.
        let cmp = FakeComparer()
        cmp.cancelling = ["I1"]
        let r = try await h.run([h.entry([a])], source: todaySource([immich("I1")]), comparer: cmp)
        #expect(r[0].status == .review && r[0].candidates == ["I1"] && r[0].note == "compare failed")
        let src = todaySource([immich("I1")])
        src.cancellingDays = [dayString]
        let r2 = try await h.run([h.entry([a])], source: src, comparer: FakeComparer())
        #expect(r2[0].status != .matched && r2[0].note == "candidates failed")
    }

    @Test func refusedKeyStopsTheMatch() async throws {
        var h = Harness()
        let a = h.asset("a")
        let h2 = h
        // A thumbnail refused with 403.
        let cmp = FakeComparer()
        cmp.refusing = ["I1"]
        await #expect(throws: ImmichRefusedError.self) {
            _ = try await h2.run([h2.entry([a])], source: todaySource([immich("I1")]), comparer: cmp)
        }
        // A day search refused with 401.
        let src = todaySource([immich("I1")])
        src.refusingDays = ["2026-12-12"]
        await #expect(throws: ImmichRefusedError.self) {
            _ = try await h2.run([h2.entry([a])], source: src, comparer: FakeComparer())
        }
        #expect(ImmichRefusedError.message == "Immich refused the key. Check the key and run again.")
    }

    @Test func partialReadGivesNoHash() throws {
        var n = 0
        let broken = Matcher.sha256(reading: {
            n += 1
            if n == 1 { return Data("abc".utf8) }
            throw CocoaError(.fileReadUnknown)
        })
        #expect(broken == nil)
        var m = 0
        let whole = Matcher.sha256(reading: {
            m += 1
            return m == 1 ? Data("abc".utf8) : Data()
        })
        #expect(whole == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func sessionKeepsCachesAcrossCalls() async throws {
        var h = Harness()
        let a = h.asset("a", date: nil), b = h.asset("b", date: nil)
        let session = MatchSession()
        let src = todaySource([immich("I1"), immich("I2")])
        let cmp = FakeComparer(["I1": 0.1, "I2": 0.9])
        _ = try await h.run([h.entry([a])], source: src, comparer: cmp, session: session)
        _ = try await h.run([h.entry("2026-12-11b.html", [a, b])], source: src, comparer: cmp, session: session)
        #expect(src.calls.count == 3)
        // a's pairs come from the session; only b is compared again.
        #expect(cmp.calls.filter { $0.hasPrefix("a.heic") }.count == 2)
        #expect(cmp.calls.filter { $0.hasPrefix("b.heic") }.count == 2)
    }

    @Test func earlierCallsClaimTheirMatches() async throws {
        var h = Harness()
        let a = h.asset("a"), b = h.asset("b", date: base.addingTimeInterval(1))
        let c = h.asset("c", date: base.addingTimeInterval(-1), bytes: "a")
        let session = MatchSession()
        let src = todaySource([immich("I1")])
        let r1 = try await h.run([h.entry("2026-12-11.html", [a])], source: src, comparer: FakeComparer(), session: session)
        #expect(r1[0].status == .matched && r1[0].immichAssetId == "I1")
        let already = Dictionary(uniqueKeysWithValues: r1.map { (Matcher.key(entryFile: $0.entryFile, assetId: $0.assetId), $0) })
        // A later call cannot take I1 ...
        let r2 = try await h.run([h.entry("2026-12-11b.html", [b])], source: src, comparer: FakeComparer(), already: already, session: session)
        #expect(r2[0].status == .review && r2[0].candidates == ["I1"] && r2[0].immichAssetId == nil)
        // ... unless its file is byte-identical to the holder's.
        let r3 = try await h.run([h.entry("2026-12-11c.html", [c])], source: src, comparer: FakeComparer(), already: already, session: session)
        #expect(r3[0].status == .matched && r3[0].immichAssetId == "I1")
        // A claim seeded from saved results works the same way.
        let fresh = MatchSession()
        fresh.claim(r1[0], file: h.folder.appendingPathComponent("a.heic"))
        let r4 = try await h.run([h.entry("2026-12-11b.html", [b])], source: src, comparer: FakeComparer(), session: fresh)
        #expect(r4[0].status == .review)
        // Reusing the holder's own result is not a clash.
        let r5 = try await h.run([h.entry("2026-12-11.html", [a])], source: src, comparer: FakeComparer(), already: already, session: session)
        #expect(r5 == r1)
    }

    @Test func pictureCandidatesAreAnnouncedFirst() async throws {
        var h = Harness()
        let a = h.asset("a", date: nil)
        let cmp = FakeComparer(["I1": 0.1, "I2": 0.9])
        _ = try await h.run([h.entry([a])], source: todaySource([immich("I1"), immich("I2")]), comparer: cmp)
        #expect(cmp.prepared == [["I1", "I2"]])
        // One candidate needs no announcement.
        let b = h.asset("b")
        let cmp2 = FakeComparer()
        _ = try await h.run([h.entry([b])], source: todaySource([immich("I1")]), comparer: cmp2)
        #expect(cmp2.prepared.isEmpty)
    }
}

// MARK: Result fields for the import (plan 3b)

@Suite struct MatchResultFieldTests {
    @Test func timeDiffIsRecorded() async throws {
        var h = Harness()
        // c is not a whole number of hours from I1 or I2, so they are no shifted time for it.
        let a = h.asset("a"), b = h.asset("b", date: nil), c = h.asset("c", date: base.addingTimeInterval(7000))
        let src = todaySource([
            immich("I1", at: base.addingTimeInterval(1)), immich("I2"),
            immich("I3", at: base.addingTimeInterval(7000 + 300)),
        ])
        let cmp = FakeComparer([
            "a.heic|I1": 0.1, "a.heic|I2": 0.9, "b.heic|I1": 0.9, "b.heic|I2": 0.1, "b.heic|I3": 0.9,
            "c.heic|I1": 0.9, "c.heic|I2": 0.9, "c.heic|I3": 0.5,
        ])
        let r = try await h.run([h.entry([a, b, c])], source: src, comparer: cmp)
        // The chosen asset of a match: seconds between the sidecar date and Immich fileCreatedAt.
        #expect(r[0].status == .matched && r[0].immichAssetId == "I1" && r[0].timeDiff == 1)
        // No sidecar date: no time difference.
        #expect(r[1].status == .matched && r[1].timeDiff == nil)
        // A review item: the first candidate's time difference and picture distance.
        #expect(r[2].status == .review && r[2].candidates == ["I3"])
        #expect(r[2].timeDiff == 300 && r[2].distance == 0.5)
    }

    @Test func retryFlagIsStructured() async throws {
        var h = Harness()
        let ok = h.asset("ok"), gone = h.asset("gone", create: false), bad = h.asset("bad")
        h.infos["bad.heic"] = nil
        let cmpFail = h.asset("cf", date: nil), dayFail = h.asset("df")
        let src = FakeSource([dayString: [immich("I1")], "2026-12-12": [immich("I9", at: base.addingTimeInterval(86400))]])
        let cmp = FakeComparer(["I9": 0.9])
        cmp.failing = ["I1"]
        let r1 = try await h.run([h.entry([ok, gone, bad])], source: todaySource([immich("I1")]), comparer: FakeComparer())
        #expect(r1.map(\.retry) == [false, true, true])
        let r2 = try await h.run([h.entry([cmpFail])], source: src, comparer: cmp)
        #expect(r2[0].note == "compare failed" && r2[0].retry)
        let failing = todaySource([immich("I1")])
        failing.failingDays = ["2026-12-12"]
        let r3 = try await h.run([h.entry([dayFail])], source: failing, comparer: FakeComparer())
        #expect(r3[0].note == "candidates failed" && r3[0].retry)
    }

    @Test func missingThumbnailIsNotRetried() async throws {
        var h = Harness()
        let a = h.asset("a")
        let cmp = FakeComparer()
        cmp.missing = ["I1"]
        let r = try await h.run([h.entry([a])], source: todaySource([immich("I1")]), comparer: cmp)
        // Never trusted without a comparison, still offered, but a rerun cannot change it.
        #expect(r[0].status == .review && r[0].candidates == ["I1"])
        #expect(r[0].note == "thumbnail missing" && !r[0].retry)
        // A temporary failure wins: a rerun may change the result.
        let b = h.asset("b", date: nil)
        let both = FakeComparer()
        both.missing = ["I1"]
        both.failing = ["I2"]
        let r2 = try await h.run([h.entry([b])], source: todaySource([immich("I1"), immich("I2")]), comparer: both)
        #expect(r2[0].note == "compare failed" && r2[0].retry)
    }

    @Test func pictureMatchInOverlapGoesToReview() async throws {
        var h = Harness()
        // A journal-camera photo that is not in Immich; a library shot of the same table
        // 5 minutes earlier looks alike (0.55), the next best does not (0.95).
        let a = h.asset("a"), b = h.asset("b", date: base.addingTimeInterval(3600))
        let src = todaySource([
            immich("Table", at: base.addingTimeInterval(-300)),
            immich("Far", at: base.addingTimeInterval(-3000)),
            immich("Close", at: base.addingTimeInterval(3600 - 120)),
        ])
        let cmp = FakeComparer([
            "a.heic|Table": 0.55, "a.heic|Far": 0.95, "a.heic|Close": 0.97,
            "b.heic|Close": 0.45, "b.heic|Table": 0.95, "b.heic|Far": 0.96,
        ])
        let r = try await h.run([h.entry([a, b])], source: src, comparer: cmp, config: MatcherConfig())
        // Above 0.50: review, best first and suggested, with its distance and time gap.
        #expect(r[0].status == .review && r[0].immichAssetId == nil && r[0].method == nil)
        #expect(r[0].candidates == ["Table"] && r[0].suggested == "Table")
        #expect(r[0].distance == 0.55 && r[0].timeDiff == 300)
        // At or below 0.50: matched by picture as before.
        #expect(r[1].status == .matched && r[1].method == .picture && r[1].immichAssetId == "Close")
        #expect(r[1].suggested == nil)

        // A suggestion is never an asset that another item holds ...
        let c = h.asset("c", date: base.addingTimeInterval(7200))
        let d = h.asset("d", date: base.addingTimeInterval(7200 + 600))
        let held = todaySource([immich("Held", at: base.addingTimeInterval(7200))])
        let r2 = try await h.run(
            [h.entry([c, d])], source: held,
            comparer: FakeComparer(["c.heic|Held": 0.3, "d.heic|Held": 0.55]), config: MatcherConfig())
        #expect(r2[0].status == .matched && r2[0].immichAssetId == "Held")
        #expect(r2[1].status == .review && r2[1].candidates == ["Held"] && r2[1].suggested == nil)
        // ... nor one that two items would get.
        let e = h.asset("e", date: nil), f = h.asset("f", date: nil)
        let r3 = try await h.run(
            [h.entry([e, f])], source: todaySource([immich("Both")]),
            comparer: FakeComparer(["e.heic|Both": 0.55, "f.heic|Both": 0.56]), config: MatcherConfig())
        #expect(r3.map(\.status) == [.review, .review] && r3.map(\.suggested) == [nil, nil])
        // A failed comparison leaves nothing suggested.
        let g = h.asset("g", date: nil)
        let failing = FakeComparer(["I2": 0.55])
        failing.failing = ["I1"]
        let r4 = try await h.run(
            [h.entry([g])], source: todaySource([immich("I1"), immich("I2")]), comparer: failing,
            config: MatcherConfig())
        #expect(r4[0].status == .review && r4[0].note == "compare failed" && r4[0].suggested == nil)
    }

    @Test func duplicateKeyGetsOneResult() async throws {
        var h = Harness()
        let a = h.asset("a"), twin = h.asset("a2")
        let again = ExportAsset(id: "a", kind: twin.kind, file: twin.file, sidecar: twin.sidecar)
        let entry = h.entry([a, again])
        let cmp = FakeComparer()
        let r = try await h.run([entry], source: todaySource([immich("I1")]), comparer: cmp)
        // The first asset with a key is matched; the parser reports the second.
        #expect(r.count == 1 && r[0].file == "a.heic")
        #expect(cmp.calls == ["a.heic|I1"])
        let summary = RunSummary(
            export: ExportParseResult(root: h.folder, entries: [entry], issues: []), results: r,
            missingThumbnails: 0)
        #expect(summary.counts.total == 1 && summary.results.count == 1)
        // The runner saves one result per key.
        let infos = h.infos
        let out = tempFolder("oj-out")
        let runner = MatchRunner(
            matcher: Matcher(source: todaySource([immich("I1")]), comparer: FakeComparer(), config: testConfig()),
            out: out,
            probe: { url in
                guard let i = infos[url.lastPathComponent] else { throw MediaProbeError.unreadable("") }
                return i
            })
        let export = ExportParseResult(root: h.folder, entries: [entry, entry], issues: [])
        let run = try await runner.run(export, entries: export.entries, progress: { _ in })
        let saved = try #require(try MatchStore.load(out: out)).results
        #expect(run.results.count == 1 && saved.count == 1 && saved[0].file == "a.heic")
    }

    @Test func resultRecordsExportFile() async throws {
        var h = Harness()
        let a = h.asset("a"), m = h.asset("m", kind: .multiPinMap, ext: "png"), g = h.asset("g", create: false)
        let r = try await h.run([h.entry([a, m, g])], source: todaySource([immich("I1")]), comparer: FakeComparer())
        #expect(r.map(\.file) == ["a.heic", "m.png", "g.heic"])
    }
}

// MARK: Capture times shifted by whole hours (time zones)

@Suite struct ShiftedTimeTests {
    let hour: TimeInterval = 3600

    @Test func shiftedTimeIsMatched() async throws {
        var h = Harness()
        // Immich holds the photo 3 h later: the capture time was stored in another time zone.
        let a = h.asset("a")
        let r1 = try await h.run(
            [h.entry([a])], source: todaySource([immich("I1", at: base.addingTimeInterval(3 * hour))]),
            comparer: FakeComparer(["I1": 0.5]))
        #expect(r1[0].status == .matched && r1[0].immichAssetId == "I1" && r1[0].method == .timeShifted)
        #expect(r1[0].distance == 0.5 && r1[0].timeDiff == 3 * hour)
        // Earlier, with a second of drift: still a shifted time match; timeDiff is the real gap.
        let r2 = try await h.run(
            [h.entry([a])], source: todaySource([immich("I2", at: base.addingTimeInterval(-3 * hour + 1))]),
            comparer: FakeComparer(["I2": 0.5]))
        #expect(r2[0].status == .matched && r2[0].method == .timeShifted && r2[0].timeDiff == 3 * hour - 1)
        // One picture check, as for an exact time: too different goes to review.
        let r3 = try await h.run(
            [h.entry([a])], source: todaySource([immich("I1", at: base.addingTimeInterval(3 * hour))]),
            comparer: FakeComparer(["I1": 0.7]))
        #expect(r3[0].status == .review && r3[0].candidates == ["I1"])
        // Several at the shifted second: the burst rules pick by picture.
        let burst = todaySource([
            immich("B1", at: base.addingTimeInterval(2 * hour)), immich("B2", at: base.addingTimeInterval(2 * hour + 1)),
        ])
        let r4 = try await h.run([h.entry([a])], source: burst, comparer: FakeComparer(["B1": 0.1, "B2": 0.5]))
        #expect(r4[0].status == .matched && r4[0].immichAssetId == "B1" && r4[0].method == .timeShiftedAndPicture)
        #expect(MatchCounts(r1 + r4).byTimeShifted == 2)
    }

    @Test func exactTimeBeatsShifted() async throws {
        var h = Harness()
        let a = h.asset("a"), b = h.asset("b", date: base.addingTimeInterval(-3 * hour))
        let src = { todaySource([immich("I1"), immich("I2", at: base.addingTimeInterval(3 * hour))]) }
        // I1 is at a's second, I2 three hours off: the exact one wins, even with a worse picture.
        let r = try await h.run([h.entry([a])], source: src(), comparer: FakeComparer(["I1": 0.3, "I2": 0.1]))
        #expect(r[0].status == .matched && r[0].immichAssetId == "I1" && r[0].method == .time)
        // Two journal photos want I1: a at its second, b three hours off (with a closer picture).
        // The exact one keeps it.
        let both = try await h.run(
            [h.entry([a, b])], source: src(),
            comparer: FakeComparer(["a.heic|I1": 0.3, "a.heic|I2": 0.9, "b.heic|I1": 0.1, "b.heic|I2": 0.9]))
        #expect(both[0].status == .matched && both[0].immichAssetId == "I1")
        #expect(both[1].status == .review && both[1].immichAssetId == nil)
    }

    @Test func shiftedHalfHourIsNotTimeMatch() async throws {
        var h = Harness()
        let a = h.asset("a")
        let r = try await h.run(
            [h.entry([a])], source: todaySource([immich("I1", at: base.addingTimeInterval(1.5 * hour))]),
            comparer: FakeComparer(["I1": 0.2]))
        // Not a whole hour: the picture decides.
        #expect(r[0].status == .matched && r[0].method == .picture)
        let r2 = try await h.run(
            [h.entry([a])], source: todaySource([immich("I1", at: base.addingTimeInterval(3 * hour + 3))]),
            comparer: FakeComparer(["I1": 0.5]))
        // Three hours and 3 s: outside the 2 s tolerance, so no time match.
        #expect(r2[0].status == .review && r2[0].method == nil)
    }

    @Test func shiftedBeyond14hIgnored() async throws {
        var h = Harness()
        let a = h.asset("a")
        let next = "2026-12-12"
        let r14 = try await h.run(
            [h.entry([a])], source: FakeSource([next: [immich("I14", at: base.addingTimeInterval(14 * hour))]]),
            comparer: FakeComparer(["I14": 0.2]))
        #expect(r14[0].status == .matched && r14[0].method == .timeShifted)
        let r15 = try await h.run(
            [h.entry([a])], source: FakeSource([next: [immich("I15", at: base.addingTimeInterval(15 * hour))]]),
            comparer: FakeComparer(["I15": 0.2]))
        #expect(r15[0].status == .matched && r15[0].method == .picture)
    }

    @Test func shiftedFailingAspectGoesToReview() async throws {
        var h = Harness()
        // A square crop; Immich holds the 4:3 original 3 h off, and a square look-alike.
        let a = h.asset("a", info: MediaInfo(isVideo: false, width: 3000, height: 3000, duration: nil))
        let src = todaySource([
            immich("Orig", at: base.addingTimeInterval(3 * hour)),
            immich("Other", at: base.addingTimeInterval(600), w: 3000, h: 3000),
        ])
        let r = try await h.run([h.entry([a])], source: src, comparer: FakeComparer(["Orig": 0.7, "Other": 0.1]))
        #expect(r[0].status == .review && r[0].candidates == ["Orig", "Other"] && r[0].note == "edited copy?")
    }
}
