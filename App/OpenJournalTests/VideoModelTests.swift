import AVFoundation
import Foundation
import Testing
import UIKit
import OpenJournalCore
@testable import OpenJournal

@MainActor
struct VideoModelTests {
    private let key = "secret-immich-key-1234"

    @Test func videoPlayerRebuildsAfterNetworkChange() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = UUID().uuidString.lowercased()
        let video: StubURLProtocol.Handler = { request in
            request.url?.path.hasSuffix("/video/playback") == true
                ? StubReply(status: 206, body: Data([0, 0])) : StubReply(status: 404)
        }
        let homeHost = StubURLProtocol.add(video)
        let awayHost = StubURLProtocol.add(video)
        // The app's selectors: the server proves its home address on this network; Immich's home address is on the
        // same host, and it is used only while that proof holds.
        let network = NetworkGeneration()
        let proof = Flag(true)
        let server = EndpointSelector(
            away: URL(string: "https://journal.example.test")!, home: URL(string: "http://\(homeHost):8097")!,
            probe: { _ in proof.value }, network: network)
        let immich = EndpointSelector.immich(
            away: URL(string: "https://\(awayHost)")!, home: URL(string: "https://\(homeHost)")!, server: server,
            ping: { _ in true })
        let media = ImmichMedia(
            selector: immich, apiKey: key, store: ThumbnailStore(directory: folder.url),
            session: StubURLProtocol.session())
        #expect(media.network === network)

        let model = VideoModel(assetId: id, media: media, statuses: VideoModel.steady)
        let running = Task { await model.run() }
        defer { running.cancel() }
        #expect(await eventually { model.streamURL != nil })
        let oldURL = try #require(model.streamURL)
        #expect(oldURL.host == homeHost)
        guard case .ready(let oldPlayer) = model.state else {
            Issue.record("expected a player, got \(model.state)")
            return
        }
        #expect(oldPlayer.currentItem != nil)
        let homeChecks = StubURLProtocol.requests(homeHost).count

        // The iPhone leaves home: the proof no longer holds on the new network.
        proof.value = false
        network.advance()
        // The old player stops and drops its item: nothing more goes to the old URL.
        #expect(await eventually { oldPlayer.currentItem == nil })
        #expect(oldPlayer.rate == 0)
        // The new player comes from the selector's choice now: the away address.
        #expect(await eventually { model.streamURL?.host == awayHost })
        #expect(model.streamURL != oldURL)
        #expect(model.streamURL?.path == "/api/assets/\(id)/video/playback")
        #expect(StubURLProtocol.requests(homeHost).count == homeChecks)
        #expect(StubURLProtocol.requests(awayHost).last?.value(forHTTPHeaderField: "x-api-key") == key)
        // It continues from where the old one stopped.
        #expect(model.resumePoint != nil)

        // The stop itself does not wait: it happens in the same call.
        guard case .ready(let secondPlayer) = model.state else {
            Issue.record("expected a player, got \(model.state)")
            return
        }
        model.networkChanged()
        #expect(secondPlayer.currentItem == nil)
        #expect(model.state == .loading)
        #expect(await eventually { model.streamURL?.host == awayHost })
    }

    @Test func playersNeverUseExternalPlayback() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = UUID().uuidString.lowercased()
        let media = FakeImmichServer(videos: [id]).media(store: ThumbnailStore(directory: folder.url))
        let model = VideoModel(assetId: id, media: media, statuses: VideoModel.steady)
        await model.load()
        guard case .ready(let player) = model.state else {
            Issue.record("expected a player, got \(model.state)")
            return
        }
        #expect(!player.allowsExternalPlayback)
        // After a rebuild too.
        model.networkChanged()
        #expect(await eventually { model.streamURL != nil })
        guard case .ready(let rebuilt) = model.state else {
            Issue.record("expected a player, got \(model.state)")
            return
        }
        #expect(!rebuilt.allowsExternalPlayback)
        let item = AVPlayerItem(asset: AVURLAsset(url: URL(string: "https://example.test/v")!))
        #expect(!VideoModel.makePlayer(item).allowsExternalPlayback)
    }

    @Test func tearDownStopsForGood() async throws {
        let media = FakeMedia(
            picture: .failure(URLError(.notConnectedToInternet)), video: URL(string: "https://example.test/v")!)
        let model = VideoModel(assetId: UUID().uuidString, media: media, statuses: VideoModel.steady)
        await model.load()
        guard case .ready(let player) = model.state else {
            Issue.record("expected a player, got \(model.state)")
            return
        }
        model.tearDown()
        #expect(player.currentItem == nil)
        #expect(model.state == .loading)
        #expect(model.building == nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.streamURL == nil)
    }

    /// A video that AVFoundation cannot play (its item fails): the player stops and drops its item, and the page says
    /// so instead of a black player. Immich says the asset is gone: "Not in Immich".
    @Test func failedItemShowsCannotPlay() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let broken = folder.url.appendingPathComponent("broken.mov")
        try Data("not a video".utf8).write(to: broken)

        let media = FakeMedia(picture: .failure(URLError(.notConnectedToInternet)), video: broken)
        let model = VideoModel(assetId: UUID().uuidString, media: media)
        await model.load()
        guard case .ready(let player) = model.state else {
            Issue.record("expected a player, got \(model.state)")
            return
        }
        #expect(await eventually { model.state == .unplayable })
        #expect(player.currentItem == nil)
        #expect(VideoModel.unplayableText == "This video cannot play")

        let gone = FakeMedia(
            picture: .failure(URLError(.notConnectedToInternet)), existence: .success(false), video: broken)
        let missing = VideoModel(assetId: UUID().uuidString, media: gone)
        await missing.load()
        #expect(await eventually { missing.state == .missing })
    }

    /// An item that failed on the network shows "offline" (the next network change builds the player again); any other
    /// failure asks Immich whether the asset is there.
    @Test func networkFailuresAreOffline() {
        let url = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
        let wrapped = NSError(domain: AVFoundationErrorDomain, code: -11800, userInfo: [NSUnderlyingErrorKey: url])
        let deeper = NSError(domain: "CoreMediaErrorDomain", code: -12938, userInfo: [NSUnderlyingErrorKey: wrapped])
        #expect(VideoModel.isNetworkError(url))
        #expect(VideoModel.isNetworkError(wrapped))
        #expect(VideoModel.isNetworkError(deeper))
        #expect(!VideoModel.isNetworkError(NSError(domain: AVFoundationErrorDomain, code: -11828)))
        #expect(!VideoModel.isNetworkError(nil))
    }

    /// A failed item keeps the point where the video was, so the player that the next network change builds goes on
    /// from there. A video that cannot play is not built again after a network change.
    @Test func failureKeepsThePointAndUnplayableStays() async throws {
        let (statuses, status) = AsyncStream<AVPlayerItem.Status>.makeStream()
        let media = FakeMedia(
            picture: .failure(URLError(.notConnectedToInternet)), video: URL(string: "https://example.test/v")!)
        let model = VideoModel(assetId: UUID().uuidString, media: media, statuses: { _ in statuses })
        await model.load()
        guard case .ready(let player) = model.state else {
            Issue.record("expected a player, got \(model.state)")
            return
        }
        #expect(model.resumePoint == nil)
        status.yield(.failed)
        #expect(await eventually { model.state == .unplayable })
        #expect(player.currentItem == nil)
        #expect(model.resumePoint != nil)

        model.networkChanged()
        #expect(model.state == .unplayable)
        #expect(model.building == nil)

        // The key was revoked while the video played: Immich refuses the lookup, and the page says so.
        let (refusedStatuses, refusedStatus) = AsyncStream<AVPlayerItem.Status>.makeStream()
        let revoked = VideoModel(
            assetId: UUID().uuidString,
            media: FakeMedia(
                picture: .failure(URLError(.notConnectedToInternet)), existence: .failure(ImmichError.unauthorized),
                video: URL(string: "https://example.test/v")!),
            statuses: { _ in refusedStatuses })
        await revoked.load()
        refusedStatus.yield(.failed)
        #expect(await eventually { revoked.state == .keyRefused })
    }
}
