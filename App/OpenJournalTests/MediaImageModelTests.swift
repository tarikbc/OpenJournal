import AVFoundation
import Foundation
import Testing
import UIKit
import OpenJournalCore
@testable import OpenJournal

@MainActor
struct MediaImageModelTests {
    private func immichRef(_ id: String, type: MediaType = .photo) -> MediaRef {
        MediaRef(link: .immich(assetId: id), type: type)
    }

    @Test func missingAssetShowsPlaceholder() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        // The asset was deleted in Immich: no thumbnail, and the asset lookup says 404.
        let id = UUID().uuidString.lowercased()
        let immich = FakeImmichServer()
        let media = immich.media(store: ThumbnailStore(directory: folder.url))
        let model = MediaImageModel(ref: immichRef(id), size: .thumbnail, media: media)
        #expect(model.state == .loading)
        await model.load()
        #expect(model.state == .missing)
        #expect(MediaImageModel.missingText == "Not in Immich")
        #expect(MediaImageView.accessibilityLabel(ref: model.ref, state: model.state) == "Photo, Not in Immich")
        // It asked for the picture, then for the asset: the lookup decides "missing".
        #expect(immich.requests.map { $0.url?.path ?? "" } == ["/api/assets/\(id)/thumbnail", "/api/assets/\(id)"])

        // An asset in Immich's trash is missing too.
        let trashed = UUID().uuidString.lowercased()
        let withTrash = FakeImmichServer(trashed: [trashed]).media(store: ThumbnailStore(directory: folder.url))
        let trashedModel = MediaImageModel(ref: immichRef(trashed), size: .preview, media: withTrash)
        await trashedModel.load()
        #expect(trashedModel.state == .missing)

        // A link that holds no asset id is missing without a request.
        let bad = MediaImageModel(ref: immichRef("../x"), size: .thumbnail, media: media)
        await bad.load()
        #expect(bad.state == .missing)
    }

    @Test func offlineIsNeverMissing() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = UUID().uuidString.lowercased()
        let immich = FakeImmichServer(failure: .notConnectedToInternet)
        let media = immich.media(store: ThumbnailStore(directory: folder.url))
        let model = MediaImageModel(ref: immichRef(id), size: .thumbnail, media: media)
        await model.load()
        #expect(model.state == .offline(nil))
        #expect(MediaImageView.accessibilityLabel(ref: model.ref, state: model.state) == "Photo, Immich is offline")
        // A transport error never asks whether the asset exists.
        #expect(immich.requests.count == 1)

        // A refused key, or an Immich error for an asset that is there, is not "missing" either. Immich answers for an
        // asset that is there: "Processing in Immich", after one more try.
        let refused = FakeMedia(picture: .failure(ImmichError.unauthorized))
        let refusedModel = MediaImageModel(ref: immichRef(id), size: .thumbnail, media: refused)
        await refusedModel.load()
        #expect(refusedModel.state == .keyRefused(nil))
        #expect(refused.existsCalls == 0)
        let broken = FakeMedia(picture: .failure(ImmichError.http(500)), existence: .success(true))
        let brokenModel = MediaImageModel(
            ref: immichRef(id), size: .thumbnail, media: broken, processingRetryDelay: .milliseconds(10))
        await brokenModel.load()
        #expect(brokenModel.state == .processing)
        #expect(broken.existsCalls == 2)
        let lookupFails = FakeMedia(
            picture: .failure(ImmichError.http(404)), existence: .failure(URLError(.timedOut)))
        let lookupModel = MediaImageModel(ref: immichRef(id), size: .thumbnail, media: lookupFails)
        await lookupModel.load()
        #expect(lookupModel.state == .offline(nil))

        // No Immich at all (no key): the blurred placeholder.
        let none = MediaImageModel(ref: immichRef(id), size: .thumbnail, media: nil)
        await none.load()
        #expect(none.state == .offline(nil))
    }

    @Test func newAssetShowsProcessingThenItsPicture() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        // Linked just after the upload: Immich has the asset, and makes its thumbnail a moment later.
        let id = UUID().uuidString.lowercased()
        let thumbnailRequests = RequestCount()
        let picture = TestPictures.png(width: 8, height: 6)
        let host = StubURLProtocol.add { request in
            switch request.url?.path ?? "" {
            case "/api/assets/\(id)/thumbnail":
                return thumbnailRequests.next() == 1 ? StubReply(status: 404) : StubReply(status: 200, body: picture)
            case "/api/assets/\(id)":
                return StubReply(status: 200, body: FakeImmichServer.assetJSON(id, trashed: false))
            default:
                return StubReply(status: 404)
            }
        }
        let media = ImmichMedia(
            selector: EndpointSelector(away: URL(string: "https://\(host)")!, home: nil, probe: { _ in false }),
            apiKey: "test-key", store: ThumbnailStore(directory: folder.url), session: StubURLProtocol.session())
        let model = MediaImageModel(
            ref: immichRef(id), size: .thumbnail, media: media, processingRetryDelay: .milliseconds(300))
        let load = Task { await model.load() }

        // "Processing in Immich" while it waits, never offline; then the picture.
        #expect(await eventually { model.state == .processing })
        #expect(MediaImageView.accessibilityLabel(ref: model.ref, state: model.state) == "Photo, Processing in Immich")
        await load.value
        guard case .image(let image) = model.state else {
            Issue.record("expected the picture, got \(model.state)")
            return
        }
        #expect(image.size == CGSize(width: 8, height: 6))
        #expect(thumbnailRequests.value == 2)

        // Still no thumbnail after the one more try: it stays "Processing in Immich".
        let other = UUID().uuidString.lowercased()
        let slow = FakeImmichServer(assets: [other])
        let waiting = MediaImageModel(
            ref: immichRef(other), size: .thumbnail, media: slow.media(store: ThumbnailStore(directory: folder.url)),
            processingRetryDelay: .milliseconds(10))
        await waiting.load()
        #expect(waiting.state == .processing)
        #expect(slow.requests.filter { $0.url?.path.hasSuffix("/thumbnail") == true }.count == 2)
    }

    /// Offline: the cell tries again after a network change (once the path settles), without waiting for its timer.
    @Test func offlineTriesAgainAfterANetworkChange() async throws {
        let network = NetworkGeneration()
        let media = FakeMedia(picture: .failure(URLError(.notConnectedToInternet)), network: network)
        let model = MediaImageModel(
            ref: immichRef(UUID().uuidString), size: .thumbnail, media: media, retryDelay: .seconds(3600),
            retrySettle: .milliseconds(20))
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { model.state == .offline(nil) })
        #expect(media.imageCalls == 1)

        // Back online: the next network change brings the picture.
        let picture = TestPictures.image(width: 4, height: 3)
        media.picture = .success(picture)
        network.advance()
        #expect(await eventually { model.state == .image(picture) })
        #expect(media.imageCalls == 2)
        await running.value
    }

    /// Offline with no network change (Immich came back, a weak signal got better): the cell tries again after a
    /// while, each time waiting twice as long.
    @Test func offlineTriesAgainAfterAWhile() async throws {
        let media = FakeMedia(picture: .failure(URLError(.timedOut)))
        let model = MediaImageModel(
            ref: immichRef(UUID().uuidString), size: .thumbnail, media: media, retryDelay: .milliseconds(40))
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { media.imageCalls >= 3 })
        #expect(model.state == .offline(nil))

        let picture = TestPictures.image(width: 4, height: 3)
        media.picture = .success(picture)
        #expect(await eventually { model.state == .image(picture) })
        await running.value

        // Each wait is twice the last one, at most 5 minutes.
        #expect(MediaImageModel.nextDelay(after: .seconds(30)) == .seconds(60))
        #expect(MediaImageModel.nextDelay(after: .seconds(240)) == .seconds(300))
        #expect(MediaImageModel.nextDelay(after: .seconds(300)) == .seconds(300))
    }

    /// Immich refused the key (401 or 403): the photo says so, not "offline", and says where to change the key. Full
    /// screen still shows the thumbnail this iPhone has.
    @Test func refusedKeySaysSo() async throws {
        let id = UUID().uuidString
        for error in [ImmichError.unauthorized, .forbidden] {
            let model = MediaImageModel(
                ref: immichRef(id), size: .thumbnail, media: FakeMedia(picture: .failure(error)))
            await model.load()
            #expect(model.state == .keyRefused(nil))
            #expect(
                MediaImageView.accessibilityLabel(ref: model.ref, state: model.state)
                    == "Photo, Immich refused the key. Change it in Settings.")
        }
        #expect(MediaImageModel.keyRefusedText == "Immich refused the key")
        #expect(MediaImageModel.keyRefusedHint == "Change it in Settings.")
        // The placeholder's words: full screen also says where to change the key.
        #expect(MediaImageView.keyRefusedPlaceholderText(size: .thumbnail) == "Immich refused the key")
        #expect(
            MediaImageView.keyRefusedPlaceholderText(size: .preview)
                == "Immich refused the key. Change it in Settings.")

        let thumbnail = TestPictures.image(width: 4, height: 3)
        let full = MediaImageModel(
            ref: immichRef(id), size: .preview,
            media: FakeMedia(picture: .failure(ImmichError.forbidden), disk: [.thumbnail: thumbnail]))
        await full.load()
        #expect(full.state == .keyRefused(thumbnail))

        // A video too.
        let video = VideoModel(
            assetId: id,
            media: FakeMedia(picture: .failure(ImmichError.unauthorized), videoFailure: ImmichError.unauthorized),
            statuses: VideoModel.steady)
        await video.load()
        #expect(video.state == .keyRefused)
    }

    /// Immich refused the key: waiting does not help (a new key loads every cell again), so only a network change
    /// tries again (a proxy on the away address can refuse too).
    @Test func refusedKeyTriesAgainOnlyAfterANetworkChange() async throws {
        let network = NetworkGeneration()
        let media = FakeMedia(picture: .failure(ImmichError.unauthorized), network: network)
        let model = MediaImageModel(
            ref: immichRef(UUID().uuidString), size: .thumbnail, media: media, retryDelay: .milliseconds(20),
            retrySettle: .milliseconds(5))
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { model.state == .keyRefused(nil) })
        try await Task.sleep(for: .milliseconds(200))
        #expect(media.imageCalls == 1)

        network.advance()
        #expect(await eventually { media.imageCalls == 2 })
    }

    /// Only "offline" tries again: a missing asset, a photo with no Immich, or a cell that went away stops.
    @Test func retryOnlyWhileOffline() async throws {
        let missing = FakeMedia(picture: .failure(ImmichError.http(404)), existence: .success(false))
        let gone = MediaImageModel(
            ref: immichRef(UUID().uuidString), size: .thumbnail, media: missing, retryDelay: .milliseconds(10))
        await gone.run()
        #expect(gone.state == .missing)
        #expect(missing.imageCalls == 1)

        // No Immich key: nothing to try again with.
        let keyless = MediaImageModel(
            ref: immichRef(UUID().uuidString), size: .thumbnail, media: nil, retryDelay: .milliseconds(10))
        await keyless.run()
        #expect(keyless.state == .offline(nil))

        // The cell went away: its task is cancelled and no more tries go out.
        let offline = FakeMedia(picture: .failure(URLError(.notConnectedToInternet)))
        let model = MediaImageModel(
            ref: immichRef(UUID().uuidString), size: .thumbnail, media: offline, retryDelay: .milliseconds(30))
        let running = Task { await model.run() }
        #expect(await eventually { offline.imageCalls >= 1 })
        running.cancel()
        await running.value
        let calls = offline.imageCalls
        try await Task.sleep(for: .milliseconds(150))
        #expect(offline.imageCalls == calls)
    }

    /// A new Immich key makes a new media layer: every cell loads again with it, also one that showed offline.
    @Test func loadKeyFollowsTheMediaLayer() {
        let ref = immichRef(UUID().uuidString)
        let first = FakeMedia(picture: .failure(URLError(.notConnectedToInternet)))
        let second = FakeMedia(picture: .failure(URLError(.notConnectedToInternet)))
        let key = MediaImageView.loadKey(ref: ref, size: .thumbnail, fill: nil, media: first, library: nil)
        #expect(key == MediaImageView.loadKey(ref: ref, size: .thumbnail, fill: nil, media: first, library: nil))
        #expect(key != MediaImageView.loadKey(ref: ref, size: .thumbnail, fill: nil, media: second, library: nil))
        #expect(key != MediaImageView.loadKey(ref: ref, size: .thumbnail, fill: nil, media: nil, library: nil))
    }

    @Test func offlinePreviewShowsCachedThumbnail() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = UUID().uuidString.lowercased()
        let store = ThumbnailStore(directory: folder.url)
        // Online once: the thumbnail is kept.
        _ = try await FakeImmichServer(pictures: [id: TestPictures.png(width: 8, height: 6)]).media(store: store)
            .thumbnail(id: id)
        store.clearMemory()

        let offline = FakeImmichServer(failure: .networkConnectionLost).media(store: store)
        let model = MediaImageModel(ref: immichRef(id), size: .preview, media: offline)
        await model.load()
        guard case .offline(let fallback?) = model.state else {
            Issue.record("expected the cached thumbnail, got \(model.state)")
            return
        }
        #expect(fallback.size == CGSize(width: 8, height: 6))
    }

    @Test func pictureInMemoryShowsAtOnce() async throws {
        let picture = TestPictures.image()
        let media = FakeMedia(picture: .failure(URLError(.notConnectedToInternet)), memory: picture)
        let model = MediaImageModel(ref: immichRef(UUID().uuidString), size: .thumbnail, media: media)
        #expect(model.state == .image(picture))
        await model.load()
        #expect(model.state == .image(picture))
    }

    @Test func loadedPictureShows() async throws {
        let picture = TestPictures.image()
        let model = MediaImageModel(
            ref: immichRef(UUID().uuidString, type: .livePhoto), size: .preview, media: FakeMedia(picture: .success(picture)))
        await model.load()
        #expect(model.state == .image(picture))
        #expect(MediaImageView.accessibilityLabel(ref: model.ref, state: model.state) == "Live Photo")
    }

    @Test func pendingPhotoUsesTheLibraryHook() async throws {
        let pending = MediaRef(
            link: .pending(
                PendingPhoto(
                    localIdentifier: "ABC/L0/001", sha1Base64: "AAAAAAAAAAAAAAAAAAAAAAAAAAA=",
                    capturedAt: Date(timeIntervalSince1970: 1_797_516_309), pixelWidth: 8, pixelHeight: 6)),
            type: .photo)
        let media = FakeMedia(picture: .failure(URLError(.notConnectedToInternet)))
        // No library yet (Task 3 adds it): "On iPhone".
        let waiting = MediaImageModel(ref: pending, size: .thumbnail, media: media)
        await waiting.load()
        #expect(waiting.state == .onIPhone)
        // With the library: its picture.
        let picture = TestPictures.image()
        let shown = MediaImageModel(ref: pending, size: .thumbnail, media: media, library: FakeLibrary(picture: picture))
        await shown.load()
        #expect(shown.state == .image(picture))
        #expect(media.existsCalls == 0)
    }

    @Test func videoModelSortsFailures() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = UUID().uuidString.lowercased()
        let missing = VideoModel(assetId: id, media: FakeImmichServer().media(store: ThumbnailStore(directory: folder.url)))
        await missing.load()
        #expect(missing.state == .missing)
        let offline = VideoModel(
            assetId: id,
            media: FakeImmichServer(failure: .notConnectedToInternet).media(store: ThumbnailStore(directory: folder.url)))
        await offline.load()
        #expect(offline.state == .offline)
        let playable = VideoModel(
            assetId: id, media: FakeImmichServer(videos: [id]).media(store: ThumbnailStore(directory: folder.url)),
            statuses: VideoModel.steady)
        await playable.load()
        guard case .ready(let player) = playable.state else {
            Issue.record("expected a player, got \(playable.state)")
            return
        }
        #expect((player.currentItem?.asset as? AVURLAsset)?.url.path == "/api/assets/\(id)/video/playback")
    }
}

struct ZoomStateTests {
    @Test func zoomStaysInsideThePicture() {
        let frame = CGSize(width: 100, height: 200)
        var zoom = ZoomState()
        // At 1x a drag does nothing (the page swipe gets it).
        zoom.pan(by: CGSize(width: 50, height: 0), in: frame)
        #expect(zoom.offset == .zero)
        #expect(!zoom.isZoomed)

        zoom.magnify(by: 10, in: frame)
        #expect(zoom.scale == ZoomState.maxScale)
        zoom.settle()
        // At 4x the picture moves at most (4 - 1) / 2 of the frame each way.
        zoom.pan(by: CGSize(width: 1000, height: -1000), in: frame)
        #expect(zoom.offset == CGSize(width: 150, height: -300))
        zoom.settle()

        // Pinching back below 1x snaps to 1x, centred.
        zoom.magnify(by: 0.1, in: frame)
        zoom.settle()
        #expect(zoom.scale == 1)
        #expect(zoom.offset == .zero)

        zoom.toggle()
        #expect(zoom.scale == ZoomState.doubleTapScale)
        zoom.toggle()
        #expect(zoom.scale == 1)
    }
}

/// Counts the requests a stub answers, from any thread.
private final class RequestCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }

    /// Counts one more and returns the new count.
    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}
