import AVFoundation
import Foundation
import OpenJournalCore
import UIKit
@testable import OpenJournal

enum TestPictures {
    /// A small PNG in one colour.
    static func png(width: Int = 8, height: Int = 6, color: UIColor = .systemTeal) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    static func image(width: Int = 8, height: Int = 6) -> UIImage {
        UIImage(data: png(width: width, height: height))!
    }
}

/// A fresh folder in the temporary directory. Remove it with `cleanUp()`.
struct TemporaryFolder {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("MediaTests-\(UUID().uuidString)", isDirectory: true)

    func cleanUp() { try? FileManager.default.removeItem(at: url) }

    var files: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }
}

/// A fake Immich on the URLProtocol stub: thumbnails and previews from `pictures`, asset lookups from `assets`, videos
/// from `videos`. Anything else is 404, as Immich answers for an unknown asset.
struct FakeImmichServer {
    let host: String
    let session: URLSession

    init(
        pictures: [String: Data] = [:], assets: Set<String> = [], trashed: Set<String> = [], videos: Set<String> = [],
        failure: URLError.Code? = nil, status: Int? = nil
    ) {
        host = StubURLProtocol.add { request in
            if let failure { return .failure(failure) }
            if let status { return StubReply(status: status) }
            let parts = (request.url?.path ?? "").split(separator: "/").map(String.init)
            // /api/assets/{id}[/thumbnail | /video/playback]
            guard parts.count >= 3, parts[0] == "api", parts[1] == "assets" else { return StubReply(status: 404) }
            let id = parts[2]
            switch parts.dropFirst(3).joined(separator: "/") {
            case "thumbnail":
                guard let data = pictures[id] else { return StubReply(status: 404) }
                return StubReply(status: 200, body: data)
            case "video/playback":
                return videos.contains(id) ? StubReply(status: 206, body: Data([0, 0])) : StubReply(status: 404)
            case "":
                guard assets.contains(id) || trashed.contains(id) else { return StubReply(status: 404) }
                return StubReply(status: 200, body: Self.assetJSON(id, trashed: trashed.contains(id)))
            default:
                return StubReply(status: 404)
            }
        }
        session = StubURLProtocol.session()
    }

    var url: URL { URL(string: "https://\(host)")! }
    var requests: [URLRequest] { StubURLProtocol.requests(host) }

    func media(store: ThumbnailStore, apiKey: String = "test-key") -> ImmichMedia {
        let selector = EndpointSelector(away: url, home: nil, probe: { _ in false })
        return ImmichMedia(selector: selector, apiKey: apiKey, store: store, session: session)
    }

    static func assetJSON(_ id: String, trashed: Bool) -> Data {
        let json: [String: Any] = [
            "id": id, "type": "IMAGE", "localDateTime": "2026-12-16T10:54:22.000Z",
            "fileCreatedAt": "2026-12-16T10:54:22.000Z", "checksum": "AAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            "isTrashed": trashed,
        ]
        return try! JSONSerialization.data(withJSONObject: json)
    }
}

/// A fake `MediaLoading` with set answers. It counts the lookups.
final class FakeMedia: MediaLoading, @unchecked Sendable {
    private let lock = NSLock()
    private let picture: Result<UIImage, Error>
    private let existence: Result<Bool, Error>
    private let memory: UIImage?
    private let disk: [ImmichMediaSize: UIImage]
    private let video: URL?
    let network: NetworkGeneration?
    private var _existsCalls = 0

    init(
        picture: Result<UIImage, Error>, existence: Result<Bool, Error> = .success(true), memory: UIImage? = nil,
        disk: [ImmichMediaSize: UIImage] = [:], video: URL? = nil, network: NetworkGeneration? = nil
    ) {
        self.picture = picture
        self.existence = existence
        self.memory = memory
        self.disk = disk
        self.video = video
        self.network = network
    }

    var existsCalls: Int { lock.withLock { _existsCalls } }

    func cachedImage(id: String, size: ImmichMediaSize) -> UIImage? { memory }
    func storedImage(id: String, size: ImmichMediaSize) async -> UIImage? { disk[size] }
    func image(id: String, size: ImmichMediaSize) async throws -> UIImage { try picture.get() }

    func exists(id: String) async throws -> Bool {
        lock.withLock { _existsCalls += 1 }
        return try existence.get()
    }

    func playbackAsset(id: String) async throws -> AVURLAsset {
        guard let video else { throw URLError(.notConnectedToInternet) }
        return AVURLAsset(url: video)
    }
}

/// Polls `condition` on the main actor until it holds, for up to two seconds.
@MainActor func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<400 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// A switch the fakes read from any thread.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ value: Bool) { _value = value }
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// A fake photo library for pending links.
struct FakeLibrary: PendingPhotoLoading {
    let picture: UIImage?
    func image(for photo: PendingPhoto, size: ImmichMediaSize) async -> UIImage? { picture }
}
