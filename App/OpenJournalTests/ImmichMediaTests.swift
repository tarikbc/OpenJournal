import AVFoundation
import Foundation
import Testing
import UIKit
import OpenJournalCore
@testable import OpenJournal

struct ImmichMediaTests {
    private let key = "secret-immich-key-1234"

    @MainActor @Test func videoRequestCarriesHeaderOnly() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = UUID().uuidString.lowercased()
        let immich = FakeImmichServer(videos: [id])
        let media = immich.media(store: ThumbnailStore(directory: folder.url), apiKey: key)

        let source = try await media.playbackSource(id: id)
        #expect(source.url.absoluteString == "https://\(immich.host)/api/assets/\(id)/video/playback")
        #expect(source.url.query == nil)
        #expect(!source.url.absoluteString.contains(key))
        #expect(source.headers == ["x-api-key": key])
        #expect(source.assetOptions[ImmichMedia.httpHeaderFieldsKey] as? [String: String] == ["x-api-key": key])
        #expect(ImmichMedia.httpHeaderFieldsKey == "AVURLAssetHTTPHeaderFieldsKey")

        // The check before playback: the user's own Immich, the key in the header, never in the URL.
        let check = try #require(immich.requests.last)
        #expect(check.url?.host == immich.host)
        #expect(check.url?.query == nil)
        #expect(check.url?.absoluteString.contains(key) == false)
        #expect(check.value(forHTTPHeaderField: "x-api-key") == key)
        #expect(check.value(forHTTPHeaderField: "Range") == "bytes=0-1")

        // The player item streams the same URL; the key is not in it.
        let item = try await media.playerItem(id: id)
        let asset = try #require(item.asset as? AVURLAsset)
        #expect(asset.url == source.url)
        #expect(!asset.url.absoluteString.contains(key))
    }

    @Test func videoRedirectToAnotherHostIsRefused() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let other = StubURLProtocol.add { _ in StubReply(status: 206, body: Data([0, 0])) }
        let target = try #require(URL(string: "https://\(other)/steal"))
        let host = StubURLProtocol.add { _ in StubReply(status: 302, redirect: target) }
        let selector = EndpointSelector(away: URL(string: "https://\(host)")!, home: nil, probe: { _ in false })
        let media = ImmichMedia(
            selector: selector, apiKey: key, store: ThumbnailStore(directory: folder.url),
            session: StubURLProtocol.session())

        await #expect(throws: ImmichError.http(302)) { _ = try await media.playbackSource(id: UUID().uuidString) }
        #expect(StubURLProtocol.requests(other).isEmpty)
        // The same for pictures.
        await #expect(throws: ImmichError.http(302)) { _ = try await media.thumbnail(id: UUID().uuidString) }
        #expect(StubURLProtocol.requests(other).isEmpty)
    }

    @Test func requestsFollowTheSelector() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = UUID().uuidString.lowercased()
        let png = TestPictures.png()
        // Home is chosen (its probe answers) but fails in transport; away answers.
        let home = StubURLProtocol.add { _ in .failure(.cannotConnectToHost) }
        let away = StubURLProtocol.add { request in
            request.url?.path.hasSuffix("/thumbnail") == true ? StubReply(status: 200, body: png) : StubReply(status: 404)
        }
        let homeURL = URL(string: "https://\(home)")!
        let awayURL = URL(string: "https://\(away)")!
        let selector = EndpointSelector(away: awayURL, home: homeURL, probe: { _ in true })
        let media = ImmichMedia(
            selector: selector, apiKey: key, store: ThumbnailStore(directory: folder.url),
            session: StubURLProtocol.session())

        _ = try await media.thumbnail(id: id)
        #expect(StubURLProtocol.requests(home).count == 1)
        #expect(StubURLProtocol.requests(away).count == 1)
        // The failure was reported: the next request goes to the away address at once.
        #expect(await selector.lastChoice == awayURL)
        _ = try await media.preview(id: id)
        #expect(StubURLProtocol.requests(home).count == 1)
        #expect(StubURLProtocol.requests(away).count == 2)

        // A new home choice (for example after a network change) is used by the next request: no address is kept.
        await selector.invalidate()
        _ = try? await media.exists(id: id)
        #expect(StubURLProtocol.requests(home).count == 2)
    }

    @Test func existsAnswersMissingOnlyForNotFound() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let present = UUID().uuidString.lowercased()
        let trashed = UUID().uuidString.lowercased()
        let immich = FakeImmichServer(assets: [present], trashed: [trashed])
        let media = immich.media(store: ThumbnailStore(directory: folder.url))
        #expect(try await media.exists(id: present))
        #expect(try await !media.exists(id: trashed))
        #expect(try await !media.exists(id: UUID().uuidString.lowercased()))

        // Offline or a refused key throws: the caller never reads it as missing.
        let offline = FakeImmichServer(failure: .notConnectedToInternet).media(store: ThumbnailStore(directory: folder.url))
        await #expect(throws: URLError.self) { _ = try await offline.exists(id: present) }
        let refused = FakeImmichServer(status: 401).media(store: ThumbnailStore(directory: folder.url))
        await #expect(throws: ImmichError.unauthorized) { _ = try await refused.exists(id: present) }
    }

    /// The journal's lock closes the media layer: no request with the key starts while it is closed (a picture on
    /// disk still shows), and a cell that tries again then sends nothing. The unlock opens it again.
    @MainActor @Test func closedMediaSendsNothing() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = UUID().uuidString.lowercased()
        let immich = FakeImmichServer(assets: [id], videos: [id])
        let media = immich.media(store: ThumbnailStore(directory: folder.url))
        #expect(media.isOpen)
        media.close()
        #expect(!media.isOpen)
        await #expect(throws: CancellationError.self) { _ = try await media.thumbnail(id: id) }
        await #expect(throws: CancellationError.self) { _ = try await media.exists(id: id) }
        await #expect(throws: CancellationError.self) { _ = try await media.playbackSource(id: id) }
        #expect(immich.requests.isEmpty)

        // A cell that was offline tries again under the lock: nothing goes out, and it shows no new state.
        let network = NetworkGeneration()
        let selector = EndpointSelector(away: immich.url, home: nil, probe: { _ in false }, network: network)
        let gated = ImmichMedia(
            selector: selector, apiKey: "test-key", store: ThumbnailStore(directory: folder.url),
            session: StubURLProtocol.session())
        gated.close()
        let model = MediaImageModel(
            ref: MediaRef(link: .immich(assetId: id), type: .photo), size: .thumbnail, media: gated,
            retryDelay: .milliseconds(20), retrySettle: .milliseconds(5))
        let running = Task { await model.run() }
        try await Task.sleep(for: .milliseconds(150))
        network.advance()
        try await Task.sleep(for: .milliseconds(50))
        running.cancel()
        await running.value
        #expect(immich.requests.isEmpty)

        media.open()
        #expect(try await media.exists(id: id))
        #expect(immich.requests.count == 1)
    }

    @Test func notAnAssetIdIsNeverSent() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let immich = FakeImmichServer()
        let media = immich.media(store: ThumbnailStore(directory: folder.url))
        for id in ["../server/config", "a b", "", "x?size=original"] {
            await #expect(throws: ImmichMediaError.notAnAssetId) { _ = try await media.thumbnail(id: id) }
            await #expect(throws: ImmichMediaError.notAnAssetId) { _ = try await media.playbackSource(id: id) }
            #expect(try await !media.exists(id: id))
        }
        #expect(immich.requests.isEmpty)
    }

    @Test func sessionKeepsNoURLCache() {
        let configuration = ImmichMedia.makeSession().configuration
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }
}
