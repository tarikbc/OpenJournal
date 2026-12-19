import AVFoundation
import Foundation
import OpenJournalCore
import Synchronization
import UIKit

/// What the media views need from Immich. `ImmichMedia` is the real one; tests use fakes. A reference type: a view
/// loads again when it gets another one (a new Immich key makes a new media layer).
protocol MediaLoading: AnyObject, Sendable {
    /// The picture when it is in memory now. No disk, no network, no wait.
    func cachedImage(id: String, size: ImmichMediaSize) -> UIImage?
    /// The picture from memory or disk only (for example a thumbnail to show while Immich is offline).
    func storedImage(id: String, size: ImmichMediaSize) async -> UIImage?
    /// The picture from memory, disk, or Immich.
    func image(id: String, size: ImmichMediaSize) async throws -> UIImage
    /// As `cachedImage(id:size:)`, for the picture scaled down to fill a cell (`fill` nil: the whole picture).
    func cachedImage(id: String, size: ImmichMediaSize, fill: PixelSize?) -> UIImage?
    /// As `image(id:size:)`, scaled down to fill a cell (`fill` nil: the whole picture).
    func image(id: String, size: ImmichMediaSize, fill: PixelSize?) async throws -> UIImage
    /// True when Immich has the asset. False when Immich says it does not (404), or the asset is in Immich's trash.
    /// Throws when Immich cannot answer (offline, refused key): that is never "missing".
    func exists(id: String) async throws -> Bool
    /// The video of the asset as AVFoundation streams it from Immich, with the API key in a header.
    func playbackAsset(id: String) async throws -> AVURLAsset
    /// The network changes Immich's address follows. A video player picks the address again after each change.
    var network: NetworkGeneration? { get }
}

extension MediaLoading {
    /// A loader that cannot scale down gives the whole picture.
    func cachedImage(id: String, size: ImmichMediaSize, fill: PixelSize?) -> UIImage? {
        cachedImage(id: id, size: size)
    }

    func image(id: String, size: ImmichMediaSize, fill: PixelSize?) async throws -> UIImage {
        try await image(id: id, size: size)
    }

    /// A player item for the video of the asset. The key travels in a header, never in the URL.
    @MainActor func playerItem(id: String) async throws -> AVPlayerItem {
        AVPlayerItem(asset: try await playbackAsset(id: id))
    }
}

enum ImmichMediaError: Error, Equatable, Sendable {
    /// The link does not hold an Immich asset id (a UUID), so it is never sent to Immich.
    case notAnAssetId
}

/// Thumbnails, previews and video playback from the user's own Immich.
///
/// Every request gets Immich's address from the selector at that moment (the home address only while the server's
/// home proof holds) and goes through `FailoverEndpoint.perform`: a transport failure on the home address is reported
/// to the selector and the request runs once more on the away address. The API key travels in the `x-api-key`
/// header only, never in a URL, and no request follows a redirect to another origin (`RedirectGuard.sameOrigin`).
/// The session has no URL cache: pictures are kept only in `store` (`Caches/thumbnails`, protected). The app never
/// uploads to Immich and never deletes from it. Nothing here logs asset ids or the key.
actor ImmichMedia: MediaLoading {
    /// The key AVFoundation reads for extra HTTP headers on every request of an `AVURLAsset`. It is not in the public
    /// headers; its value is this string.
    static let httpHeaderFieldsKey = "AVURLAssetHTTPHeaderFieldsKey"

    nonisolated let endpoint: ImmichEndpoint
    nonisolated let store: ThumbnailStore
    private let session: URLSession
    private nonisolated let gate = Mutex(true)

    init(selector: EndpointSelector, apiKey: String, store: ThumbnailStore, session: URLSession = ImmichMedia.makeSession()) {
        self.session = session
        self.store = store
        endpoint = ImmichEndpoint(selector: selector, apiKey: apiKey, session: session)
    }

    /// No URL cache (Immich marks thumbnails cacheable; they would land unprotected in `Cache.db`), no cookies, and
    /// no waiting for a network: offline shows the placeholder at once.
    static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }

    nonisolated var network: NetworkGeneration? { endpoint.selector.network }

    /// Open while the journal is open. Closed by the lock: no request with the key starts then, also from a picture
    /// that tries again or a video that rebuilds before its view goes away (the call throws `CancellationError`, which
    /// the views read as "no answer"). Pictures already on disk still load. It covers this type's calls only: the
    /// other users of `endpoint` (photo positions, pending links, Today's photos, the editor's search) are stopped or
    /// cleared by the lock itself.
    nonisolated var isOpen: Bool { gate.withLock { $0 } }

    /// The journal locked (`AppModel.lockNow()`).
    nonisolated func close() { gate.withLock { $0 = false } }

    /// The journal opened again (`AppModel.unlocked()`).
    nonisolated func open() { gate.withLock { $0 = true } }

    /// Throws while the media layer is closed. Runs before each `endpoint.perform` (whose address pick may probe the
    /// home address) and inside its body, so a failover's second try is checked too.
    private nonisolated func ensureOpen() throws {
        guard isOpen else { throw CancellationError() }
    }

    // MARK: Pictures

    nonisolated func cachedImage(id: String, size: ImmichMediaSize) -> UIImage? {
        cachedImage(id: id, size: size, fill: nil)
    }

    nonisolated func cachedImage(id: String, size: ImmichMediaSize, fill: PixelSize?) -> UIImage? {
        store.memoryImage(for: ThumbnailKey(assetId: id, size: size, fill: fill))
    }

    func storedImage(id: String, size: ImmichMediaSize) async -> UIImage? {
        await store.image(for: ThumbnailKey(assetId: id, size: size))
    }

    /// Immich's small picture (`size=thumbnail`).
    func thumbnail(id: String) async throws -> UIImage {
        try await image(id: id, size: .thumbnail)
    }

    /// Immich's large picture (`size=preview`), for full screen.
    func preview(id: String) async throws -> UIImage {
        try await image(id: id, size: .preview)
    }

    func image(id: String, size: ImmichMediaSize) async throws -> UIImage {
        try await image(id: id, size: size, fill: nil)
    }

    /// The picture at `size`, decoded whole (`fill` nil) or scaled down to fill a cell. Immich's file is fetched and
    /// kept on disk once per size; each cell size keeps its own smaller picture in memory.
    func image(id: String, size: ImmichMediaSize, fill: PixelSize?) async throws -> UIImage {
        guard Self.isAssetId(id) else { throw ImmichMediaError.notAnAssetId }
        let key = ThumbnailKey(assetId: id, size: size, fill: fill)
        if let image = await store.image(for: key) { return image }
        let generation = store.generation
        let session = session
        try ensureOpen()
        let data = try await endpoint.perform { client in
            try self.ensureOpen()
            return try await Self.fetch(client.thumbnailRequest(id: id, size: size), session: session)
        }
        guard let image = await store.store(data, for: key, generation: generation) else {
            throw ImmichError.invalidResponse
        }
        return image
    }

    // MARK: Asset lookup

    func exists(id: String) async throws -> Bool {
        guard Self.isAssetId(id) else { return false }
        try ensureOpen()
        let asset = try await endpoint.perform { client in
            try self.ensureOpen()
            return try await client.asset(id: id)
        }
        return asset.map { !$0.isTrashed } ?? false
    }

    // MARK: Video

    /// What AVFoundation requests for a video: the address in use now, and the key as a header.
    struct PlaybackSource: Sendable, Equatable {
        let url: URL
        let headers: [String: String]

        /// The options for `AVURLAsset`: the headers go with every request AVFoundation makes for the asset.
        var assetOptions: [String: Any] { [ImmichMedia.httpHeaderFieldsKey: headers] }
    }

    /// Checks the video on the address in use now (with the failover to the away address), then gives the request
    /// for AVFoundation. The check asks for the first two bytes through the redirect guard: a missing asset, an
    /// offline Immich, or a redirect to another origin fails here, before AVFoundation gets the key.
    func playbackSource(id: String) async throws -> PlaybackSource {
        guard Self.isAssetId(id) else { throw ImmichMediaError.notAnAssetId }
        let session = session
        try ensureOpen()
        return try await endpoint.perform { client in
            try self.ensureOpen()
            let request = client.playbackRequest(id: id)
            try await Self.check(request, session: session)
            guard let url = request.url else { throw ImmichError.invalidResponse }
            return PlaybackSource(url: url, headers: request.allHTTPHeaderFields ?? [:])
        }
    }

    func playbackAsset(id: String) async throws -> AVURLAsset {
        let source = try await playbackSource(id: id)
        return AVURLAsset(url: source.url, options: source.assetOptions)
    }

    // MARK: Plumbing

    /// Immich asset ids are UUIDs. Anything else could change the request path, so it is never sent.
    static func isAssetId(_ id: String) -> Bool {
        UUID(uuidString: id) != nil
    }

    /// Loads a request that carries the key: no redirect to another origin.
    static func fetch(_ request: URLRequest, session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(for: request, delegate: RedirectGuard.sameOrigin)
        try checkStatus(response)
        return data
    }

    /// Sends `request` for its first two bytes, reads only the answer's status, and stops.
    static func check(_ request: URLRequest, session: URLSession) async throws {
        var request = request
        request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        let (bytes, response) = try await session.bytes(for: request, delegate: RedirectGuard.sameOrigin)
        bytes.task.cancel()
        try checkStatus(response)
    }

    static func checkStatus(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw ImmichError.invalidResponse }
        switch http.statusCode {
        case 200..<300: return
        case 401: throw ImmichError.unauthorized
        case 403: throw ImmichError.forbidden
        default: throw ImmichError.http(http.statusCode)
        }
    }
}
