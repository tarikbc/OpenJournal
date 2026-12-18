import Foundation
import ImageIO
import OpenJournalCore
import Testing

@testable import MediaMatcher

private func pixelSize(_ data: Data) -> (Int, Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
    else { return nil }
    return (w, h)
}

private func files(_ folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
}

/// A clock the test moves by hand.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

@Suite struct ReviewPicturesTests {
    @Test func aHangingImmichIsLeftAloneForAMinute() async throws {
        let out = tempFolder("oj-review-out")
        let thumb = TestPictures.jpeg(seed: 1, width: 250, height: 188)
        for id in ["T1", "T2", "T3"] {
            let url = VisionComparer.thumbnailFile(cache: out.appendingPathComponent("cache"), immichAssetId: id)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try thumb.write(to: url)
        }
        let preview = TestPictures.jpeg(seed: 0, width: 1440, height: 1080)
        let (host, session) = StubURLProtocol.install { request in
            request.url?.path == "/api/assets/T1/thumbnail"
                ? StubReply(status: 0, error: .timedOut) : StubReply(status: 200, body: preview)
        }
        let client = ImmichClient(baseURL: URL(string: "https://\(host)")!, apiKey: "test-key", session: session)
        let clock = TestClock()
        let pictures = ReviewPictures(exportRoot: out, out: out, client: client, session: session, now: { clock.now })
        // The first request times out: the thumbnail is shown ...
        #expect(await pictures.immich(id: "T1")?.0 == thumb)
        // ... and for a minute Immich is not asked again: thumbnails at once.
        #expect(await pictures.immich(id: "T2")?.0 == thumb)
        #expect(StubURLProtocol.requests(host).count == 1)
        clock.advance(59)
        #expect(await pictures.immich(id: "T2")?.0 == thumb)
        #expect(StubURLProtocol.requests(host).count == 1)
        // After the minute it is asked again.
        clock.advance(2)
        #expect(await pictures.immich(id: "T3")?.0 == preview)
        #expect(StubURLProtocol.requests(host).count == 2)
        #expect(await !pictures.keyRefused)
    }

    @Test func journalPictureIsAtMost1200PixelsAndCached() async throws {
        let root = tempFolder("oj-review-export"), out = tempFolder("oj-review-out")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try TestPictures.jpeg(seed: 0, width: 2400, height: 1800).write(to: root.appendingPathComponent("Resources/A.jpg"))
        try await TestPictures.writeVideo(
            root.appendingPathComponent("Resources/V.mov"), seed: 1, width: 640, height: 480, seconds: 2)
        let pictures = ReviewPictures(exportRoot: root, out: out, client: nil, session: URLSession(configuration: .ephemeral))

        let (data, type) = try #require(await pictures.journal(file: "Resources/A.jpg"))
        #expect(type == "image/jpeg")
        let size = try #require(pixelSize(data))
        #expect(size.0 == 1200 && size.1 == 900)
        let cache = out.appendingPathComponent("cache/review")
        #expect(files(cache).count == 1 && files(cache)[0].hasSuffix(".jpg"))
        // Served from the cache the second time.
        let again = try #require(await pictures.journal(file: "Resources/A.jpg"))
        #expect(again.0 == data)
        // A video gives a frame.
        let frame = try #require(await pictures.journal(file: "Resources/V.mov"))
        #expect(pixelSize(frame.0)?.0 == 640)
        #expect(files(cache).count == 2)
        // A missing or unreadable file gives nothing.
        #expect(await pictures.journal(file: "Resources/missing.jpg") == nil)
    }

    @Test func immichPreviewIsFetchedOnceAndCached() async throws {
        let out = tempFolder("oj-review-out")
        let preview = TestPictures.jpeg(seed: 0, width: 1440, height: 1080)
        let (host, session) = StubURLProtocol.install { request in
            let size = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "size" }?.value
            if request.url?.path == "/api/assets/P1/thumbnail", size == "preview" {
                return StubReply(status: 200, body: preview)
            }
            if request.url?.path == "/api/assets/BAD/thumbnail" { return StubReply(status: 200, body: Data("<html>".utf8)) }
            return StubReply(status: 404)
        }
        let client = ImmichClient(baseURL: URL(string: "https://\(host)")!, apiKey: "test-key", session: session)
        let pictures = ReviewPictures(exportRoot: out, out: out, client: client, session: session)

        let (data, type) = try #require(await pictures.immich(id: "P1"))
        #expect(data == preview && type == "image/jpeg")
        #expect(files(out.appendingPathComponent("cache/preview")) == ["P1.jpg"])
        _ = await pictures.immich(id: "P1")
        let sent = StubURLProtocol.requests(host)
        #expect(sent.count == 1 && sent[0].value(forHTTPHeaderField: "x-api-key") == "test-key")
        // Not an image, or not there: the small thumbnail from the match run, else nothing.
        let thumb = TestPictures.jpeg(seed: 1, width: 250, height: 188)
        let small = VisionComparer.thumbnailFile(cache: out.appendingPathComponent("cache"), immichAssetId: "BAD")
        try FileManager.default.createDirectory(at: small.deletingLastPathComponent(), withIntermediateDirectories: true)
        try thumb.write(to: small)
        #expect(await pictures.immich(id: "BAD")?.0 == thumb)
        #expect(await pictures.immich(id: "NONE") == nil)
        #expect(files(out.appendingPathComponent("cache/preview")) == ["P1.jpg"])
    }

    @Test func withoutKeyOrWhenRefusedTheThumbnailIsUsed() async throws {
        let out = tempFolder("oj-review-out")
        let thumb = TestPictures.jpeg(seed: 1, width: 250, height: 188)
        for id in ["T1", "T2"] {
            let url = VisionComparer.thumbnailFile(cache: out.appendingPathComponent("cache"), immichAssetId: id)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try thumb.write(to: url)
        }
        // No key: nothing is asked.
        let offline = ReviewPictures(exportRoot: out, out: out, client: nil, session: URLSession(configuration: .ephemeral))
        #expect(await offline.immich(id: "T1")?.0 == thumb)

        // A refused key: asked once, then never again in this review.
        let (host, session) = StubURLProtocol.install { _ in StubReply(status: 401) }
        let client = ImmichClient(baseURL: URL(string: "https://\(host)")!, apiKey: "test-key", session: session)
        let refused = ReviewPictures(exportRoot: out, out: out, client: client, session: session)
        #expect(await refused.immich(id: "T1")?.0 == thumb)
        #expect(await refused.immich(id: "T2")?.0 == thumb)
        #expect(StubURLProtocol.requests(host).count == 1)
        #expect(await refused.keyRefused)
    }
}
