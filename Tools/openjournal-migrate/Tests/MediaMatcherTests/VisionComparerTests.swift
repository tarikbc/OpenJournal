import AppleJournalExport
import Foundation
import OpenJournalCore
import Testing

@testable import MediaMatcher

@Suite struct VisionComparerTests {
    @Test func visionDistanceSmallerForSamePicture() async throws {
        let dir = tempFolder("oj-vision")
        let exportFile = dir.appendingPathComponent("a.jpg")
        try TestPictures.jpeg(seed: 0, width: 1200, height: 900).write(to: exportFile)
        let immich = FakeImmich(
            assets: [],
            thumbnails: [
                "same": TestPictures.jpeg(seed: 0, width: 320, height: 240),
                "other": TestPictures.jpeg(seed: 1, width: 320, height: 240),
            ])
        let cache = dir.appendingPathComponent("cache")
        let cmp = VisionComparer(client: immich.client, cache: cache, session: immich.session)

        let same = try await cmp.distance(exportFile: exportFile, immichAssetId: "same")
        let other = try await cmp.distance(exportFile: exportFile, immichAssetId: "other")
        #expect(same < other)

        // The thumbnail request asks for the small size and carries the key.
        let first = try #require(immich.thumbnailRequests.first)
        #expect(first.url?.query == "size=thumbnail")
        #expect(first.value(forHTTPHeaderField: "x-api-key") == "test-key")

        // Thumbnails and feature prints are cached on disk.
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: cache.appendingPathComponent("immich/same.jpg").path))
        #expect(fm.fileExists(atPath: cache.appendingPathComponent("prints/same.print").path))
        let prints = try fm.contentsOfDirectory(atPath: cache.appendingPathComponent("prints").path)
        #expect(prints.filter { $0.hasPrefix("export-") && $0.hasSuffix(".print") }.count == 1)

        // A new comparer on the same cache downloads nothing and gives the same distance.
        let again = VisionComparer(client: immich.client, cache: cache, session: immich.session)
        let before = immich.requests.count
        #expect(try await again.distance(exportFile: exportFile, immichAssetId: "same") == same)
        #expect(immich.requests.count == before)
    }

    @Test func videoExportUsesAFrame() async throws {
        let dir = tempFolder("oj-vision")
        let movie = dir.appendingPathComponent("v.mov")
        try await TestPictures.writeVideo(movie, seed: 0, width: 640, height: 480, seconds: 2)
        let immich = FakeImmich(
            assets: [],
            thumbnails: [
                "same": TestPictures.jpeg(seed: 0, width: 320, height: 240),
                "other": TestPictures.jpeg(seed: 1, width: 320, height: 240),
            ])
        let cmp = VisionComparer(
            client: immich.client, cache: dir.appendingPathComponent("cache"),
            session: immich.session)
        let same = try await cmp.distance(exportFile: movie, immichAssetId: "same")
        let other = try await cmp.distance(exportFile: movie, immichAssetId: "other")
        #expect(same < other)
    }

    @Test func missingThumbnailIsPermanent() async throws {
        let dir = tempFolder("oj-vision")
        let exportFile = dir.appendingPathComponent("a.jpg")
        try TestPictures.jpeg(seed: 0, width: 400, height: 300).write(to: exportFile)
        let immich = FakeImmich(assets: [], thumbnails: [:])
        let cache = dir.appendingPathComponent("cache")
        let cmp = VisionComparer(client: immich.client, cache: cache, session: immich.session)

        await #expect(throws: VisionComparerError.thumbnailMissing) {
            try await cmp.distance(exportFile: exportFile, immichAssetId: "gone")
        }
        await #expect(throws: VisionComparerError.thumbnailMissing) {
            try await cmp.distance(exportFile: exportFile, immichAssetId: "gone")
        }
        #expect(immich.thumbnailRequests.count == 1)

        // Remembered on disk for the next run, and skipped by prepare.
        let next = VisionComparer(client: immich.client, cache: cache, session: immich.session)
        await next.prepare(exportFile: exportFile, immichAssetIds: ["gone"])
        await #expect(throws: VisionComparerError.thumbnailMissing) {
            try await next.distance(exportFile: exportFile, immichAssetId: "gone")
        }
        #expect(immich.thumbnailRequests.count == 1)
    }

    @Test func refusedThumbnailOrSearchStopsTheMatcher() async throws {
        let dir = tempFolder("oj-vision")
        try TestPictures.jpeg(seed: 0, width: 400, height: 300).write(to: dir.appendingPathComponent("a.jpg"))
        let noon = Date(timeIntervalSince1970: 1_796_990_400)
        let search = try JSONSerialization.data(withJSONObject: [
            "assets": [
                "items": [FakeImmich.asset("I0", at: noon, localDay: "2026-12-11", width: 400, height: 300)],
                "nextCursor": NSNull(),
            ]
        ])
        let asset = ExportAsset(id: "a", kind: .photo, file: "a.jpg", sidecar: Sidecar(date: noon))
        let entry = ExportEntry(sourceFile: "Entries/2026-12-11.html", day: "2026-12-11", title: nil, assets: [asset])
        for (searchStatus, thumbStatus) in [(200, 403), (200, 401), (401, 200), (403, 200)] {
            let (host, session) = StubURLProtocol.install { request in
                if request.url?.path.hasSuffix("/search/metadata") == true {
                    return StubReply(status: searchStatus, body: search)
                }
                return StubReply(status: thumbStatus, body: TestPictures.jpeg(seed: 0, width: 160, height: 120))
            }
            let client = ImmichClient(baseURL: URL(string: "https://\(host)")!, apiKey: "k", session: session)
            let matcher = Matcher(
                source: ImmichCandidateSource(client: client),
                comparer: VisionComparer(
                    client: client, cache: dir.appendingPathComponent("cache-\(searchStatus)-\(thumbStatus)"),
                    session: session),
                config: MatcherConfig())
            await #expect(throws: ImmichRefusedError.self, "search \(searchStatus), thumbnail \(thumbStatus)") {
                _ = try await matcher.match(
                    [entry], exportFolder: dir, probe: { try await MediaProbe.probe($0) }, already: [:])
            }
        }
    }

    @Test func prepareFetchesEachThumbnailOnce() async throws {
        let dir = tempFolder("oj-vision")
        let exportFile = dir.appendingPathComponent("a.jpg")
        try TestPictures.jpeg(seed: 0, width: 400, height: 300).write(to: exportFile)
        var thumbs: [String: Data] = [:]
        for i in 0..<6 { thumbs["t\(i)"] = TestPictures.jpeg(seed: i, width: 160, height: 120) }
        let immich = FakeImmich(assets: [], thumbnails: thumbs)
        let cmp = VisionComparer(
            client: immich.client, cache: dir.appendingPathComponent("cache"),
            session: immich.session)

        await cmp.prepare(
            exportFile: exportFile, immichAssetIds: ["t0", "t1", "t2", "t3", "t4", "t5", "t0", "nope"])
        #expect(immich.thumbnailRequests.count == 7)
        for i in 0..<6 {
            _ = try await cmp.distance(exportFile: exportFile, immichAssetId: "t\(i)")
        }
        #expect(immich.thumbnailRequests.count == 7)
        await #expect(throws: VisionComparerError.thumbnailMissing) {
            try await cmp.distance(exportFile: exportFile, immichAssetId: "nope")
        }
        #expect(immich.thumbnailRequests.count == 7)
    }

    @Test func badExportFilePrintedOnce() async throws {
        let dir = tempFolder("oj-vision")
        let bad = dir.appendingPathComponent("bad.jpg")
        try Data("not a picture".utf8).write(to: bad)
        let immich = FakeImmich(
            assets: [],
            thumbnails: [
                "t0": TestPictures.jpeg(seed: 0, width: 160, height: 120),
                "t1": TestPictures.jpeg(seed: 1, width: 160, height: 120),
            ])
        let cmp = VisionComparer(
            client: immich.client, cache: dir.appendingPathComponent("cache"),
            session: immich.session)
        await cmp.prepare(exportFile: bad, immichAssetIds: ["t0", "t1"])
        for id in ["t0", "t1", "t0"] {
            await #expect(throws: VisionComparerError.unreadablePicture) {
                try await cmp.distance(exportFile: bad, immichAssetId: id)
            }
        }
        // One decode for the bad file, and no download for it.
        #expect(await cmp.exportDecodes == 1)
        #expect(immich.thumbnailRequests.isEmpty)
    }

    @Test func cacheKeyChangesWithFile() throws {
        let dir = tempFolder("oj-stamp")
        let file = dir.appendingPathComponent("Resources/a.jpg")
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("one".utf8).write(to: file)
        let fm = FileManager.default
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        let print1 = VisionComparer.exportPrintName(file)
        let thumb1 = ReportWriter.exportThumbnailPath(root: dir, file: "Resources/a.jpg")
        #expect(VisionComparer.exportPrintName(file) == print1)
        #expect(print1.hasPrefix("export-") && print1.hasSuffix(".print"))
        #expect(thumb1.hasPrefix("thumbs/e-") && thumb1.hasSuffix(".jpg"))

        // Other size, same time.
        try Data("three".utf8).write(to: file)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: file.path)
        let print2 = VisionComparer.exportPrintName(file)
        let thumb2 = ReportWriter.exportThumbnailPath(root: dir, file: "Resources/a.jpg")
        #expect(print2 != print1 && thumb2 != thumb1)

        // Same size, other time.
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000_000)], ofItemAtPath: file.path)
        #expect(VisionComparer.exportPrintName(file) != print2)
        #expect(ReportWriter.exportThumbnailPath(root: dir, file: "Resources/a.jpg") != thumb2)
    }

    @Test func downloadGateAllowsFourAtOnce() async throws {
        let gate = DownloadGate(limit: 4)
        let meter = Meter()
        await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    try await gate.acquire()
                    await meter.enter()
                    try await Task.sleep(for: .milliseconds(20))
                    await meter.leave()
                    await gate.release()
                }
            }
        }
        #expect(await meter.peak == 4)
        #expect(await meter.total == 12)
    }

    @Test func cancelledWaiterLeavesTheGate() async throws {
        let gate = DownloadGate(limit: 1)
        try await gate.acquire()
        let waiter = Task { try await gate.acquire() }
        try await Task.sleep(for: .milliseconds(20))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        await gate.release()
        // The permit is free again.
        try await gate.acquire()
        await gate.release()
    }

    @Test func immichSourceCachesEachDay() async throws {
        let noon = Date(timeIntervalSince1970: 1_796_990_400)  // 2026-12-11T12:00:00Z
        let immich = FakeImmich(
            assets: [
                FakeImmich.asset("A", at: noon, localDay: "2026-12-11", width: 4, height: 3),
                FakeImmich.asset("B", at: noon, localDay: "2026-12-12", width: 4, height: 3),
            ], thumbnails: [:])
        let source = ImmichCandidateSource(client: immich.client)
        let first = try await source.assets(day: "2026-12-11")
        let second = try await source.assets(day: "2026-12-11")
        #expect(first.map(\.id) == ["A"])
        #expect(second == first)
        #expect(immich.searchRequests.count == 1)
    }
}

actor Meter {
    private var now = 0
    private(set) var peak = 0
    private(set) var total = 0
    func enter() {
        now += 1
        total += 1
        peak = max(peak, now)
    }
    func leave() { now -= 1 }
}
