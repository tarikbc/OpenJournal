import Foundation
import ImageIO
import OpenJournalCore

/// The pictures of the review page, made or fetched when the page asks for them:
///
/// - a journal photo: a JPEG of at most 1200 px from the export file (upright; a video's frame
///   at 0.5 s), cached as `<out>/cache/review/<key>.jpg` (the key changes with the file);
/// - an Immich candidate: its `preview`, fetched from the user's Immich with the API key and
///   cached as `<out>/cache/preview/<id>.jpg`. Without a key, when Immich refuses it, or when
///   the fetch fails, the small thumbnail from the match run (`<out>/cache/immich/<id>.jpg`).
///   After a transport error or a timeout, Immich is not asked for a minute: a hanging server
///   never holds the page back.
///
/// Nothing goes anywhere except the user's own Immich.
public actor ReviewPictures {
    public static let journalPixels = 1200
    /// How long Immich is left alone after a transport error or a timeout.
    public static let pause: TimeInterval = 60
    /// Seconds one preview request may take.
    static let requestTimeout: TimeInterval = 10

    nonisolated let exportRoot: URL
    nonisolated let out: URL
    nonisolated let client: ImmichClient?
    nonisolated let session: URLSession
    nonisolated let downloads = DownloadGate(limit: 4)
    nonisolated let decodes = DownloadGate(limit: 4)
    nonisolated let now: @Sendable () -> Date
    /// Immich answered 401 or 403: no more preview requests in this review.
    public private(set) var keyRefused = false
    private var failed: Set<String> = []
    private var pausedUntil: Date?

    /// `client` is nil without an API key: only the cached thumbnails are shown then.
    public init(
        exportRoot: URL, out: URL, client: ImmichClient?, session: URLSession,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.now = now
        self.exportRoot = exportRoot
        self.out = out
        self.client = client
        self.session = session
        for sub in ["cache/review", "cache/preview"] {
            try? FileManager.default.createDirectory(
                at: out.appendingPathComponent(sub), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
    }

    /// The bytes and content type of the journal picture for `file` (relative to the export
    /// root), or nil when the file is missing or unreadable.
    public nonisolated func journal(file: String) async -> (Data, String)? {
        let source = exportRoot.appendingPathComponent(file)
        guard FileManager.default.fileExists(atPath: source.path) else { return nil }
        let key = FileStamp.key(source, name: file).prefix(32)
        let target = out.appendingPathComponent("cache/review/\(key).jpg")
        if let data = try? Data(contentsOf: target) { return (data, "image/jpeg") }
        guard (try? await decodes.acquire()) != nil else { return nil }
        let image = try? await MediaFrames.picture(of: source, maxPixel: Self.journalPixels)
        await decodes.release()
        guard let image, let data = MediaFrames.jpeg(image, quality: 0.85) else { return nil }
        try? data.write(to: target, options: .atomic)
        return (data, "image/jpeg")
    }

    /// The bytes and content type of the best picture there is of Immich asset `id`.
    public nonisolated func immich(id: String) async -> (Data, String)? {
        let name = VisionComparer.fileName(id)
        let target = out.appendingPathComponent("cache/preview/\(name).jpg")
        if let data = try? Data(contentsOf: target), let type = Self.webType(data) {
            return (data, type)
        }
        // Only plain ids reach Immich (they are UUIDs); anything else uses the thumbnail.
        if let client, name == id, await shouldAsk(id), let fetched = await fetch(id, client, to: target) {
            return fetched
        }
        let thumb = VisionComparer.thumbnailFile(cache: out.appendingPathComponent("cache"), immichAssetId: id)
        if let data = try? Data(contentsOf: thumb), let type = Self.webType(data) {
            return (data, type)
        }
        return nil
    }

    private func shouldAsk(_ id: String) -> Bool {
        if let until = pausedUntil, now() < until { return false }
        return !keyRefused && !failed.contains(id)
    }
    private func refuse() { keyRefused = true }
    private func pauseImmich() { pausedUntil = now().addingTimeInterval(Self.pause) }
    private func markFailed(_ id: String) { failed.insert(id) }

    private nonisolated func fetch(_ id: String, _ client: ImmichClient, to target: URL) async -> (Data, String)? {
        guard (try? await downloads.acquire()) != nil else { return nil }
        // Asked again after the wait: Immich may have failed meanwhile.
        guard await shouldAsk(id) else {
            await downloads.release()
            return nil
        }
        var request = client.thumbnailRequest(id: id, size: .preview)
        request.timeoutInterval = Self.requestTimeout
        let result = try? await session.data(for: request)
        await downloads.release()
        guard let (data, response) = result else {
            // A transport error or a timeout: leave Immich alone for a while.
            await pauseImmich()
            return nil
        }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300:
            var body = data
            var type = Self.webType(data)
            if type == nil, MediaFrames.looksLikeImage(data),
                let image = MediaFrames.picture(data: data, maxPixel: 2048),
                let jpeg = MediaFrames.jpeg(image, quality: 0.85)
            {
                body = jpeg
                type = "image/jpeg"
            }
            guard let type else {
                await markFailed(id)
                return nil
            }
            try? body.write(to: target, options: .atomic)
            return (body, type)
        case 401, 403:
            await refuse()
            return nil
        default:
            await markFailed(id)
            return nil
        }
    }

    /// The content type of a picture a browser shows, or nil for anything else.
    static func webType(_ data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let type = CGImageSourceGetType(source) as String?
        else { return nil }
        switch type {
        case "public.jpeg": return "image/jpeg"
        case "public.png": return "image/png"
        case "org.webmproject.webp": return "image/webp"
        case "com.compuserve.gif": return "image/gif"
        default: return nil
        }
    }
}
