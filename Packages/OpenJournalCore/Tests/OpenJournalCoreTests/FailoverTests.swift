import Foundation
import Testing

@testable import OpenJournalCore

private let away = URL(string: "https://journal.example.com")!
private let home = URL(string: "http://journal.local:8097")!
private let feed = "0123456789abcdef0123456789abcdef"

/// One server address as the failover API sees it: records calls and fails when told.
private actor RecordingAPI: JournalAPI {
    private(set) var calls: [String] = []
    private var error: Error?

    func fail(with error: Error?) { self.error = error }

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        calls.append("changes")
        if let error { throw error }
        return ([], since + 1, feed)
    }

    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        calls.append("changes")
        if let error { throw error }
        return ([ChangesPage(changes: [], cursor: since + 1, more: false, feedId: feed)], feed)
    }

    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        calls.append("put")
        if let error { throw error }
        return PutResult(seq: 7, feedId: feed)
    }
}

struct FailoverJournalAPITests {
    private struct Rig {
        let probe: FakeProbe
        let selector: EndpointSelector
        let homeAPI: RecordingAPI
        let awayAPI: RecordingAPI
        let api: FailoverJournalAPI

        init(home homeURL: URL? = home, homeAnswers: Bool = true) {
            let probe = FakeProbe(answer: homeAnswers)
            let selector = EndpointSelector(away: away, home: homeURL, probe: { await probe.probe($0) })
            let homeAPI = RecordingAPI()
            let awayAPI = RecordingAPI()
            self.probe = probe
            self.selector = selector
            self.homeAPI = homeAPI
            self.awayAPI = awayAPI
            api = FailoverJournalAPI(selector: selector) { url in url == away ? awayAPI : homeAPI }
        }
    }

    @Test func usesHomeWhenItAnswers() async throws {
        let rig = Rig()
        let result = try await rig.api.putEntry(id: UUID(), revision: 1, blob: Data([1]))
        #expect(result == PutResult(seq: 7, feedId: feed))
        #expect(await rig.homeAPI.calls == ["put"])
        #expect(await rig.awayAPI.calls.isEmpty)
    }

    @Test func transportFailureOnHomeRetriesOnceOnAway() async throws {
        let rig = Rig()
        await rig.homeAPI.fail(with: URLError(.timedOut))
        let result = try await rig.api.putEntry(id: UUID(), revision: 1, blob: Data([1]))
        #expect(result.seq == 7)
        #expect(await rig.homeAPI.calls == ["put"])
        #expect(await rig.awayAPI.calls == ["put"])
        // Home is marked down: the next call goes to away with no new probe.
        let page = try await rig.api.allChanges(since: 4)
        #expect(page.cursor == 5)
        #expect(await rig.homeAPI.calls == ["put"])
        #expect(await rig.awayAPI.calls == ["put", "changes"])
        #expect(await rig.probe.calls.count == 1)
        #expect(await rig.selector.lastChoice == away)
    }

    @Test func pullRetriesOnAwayToo() async throws {
        let rig = Rig()
        await rig.homeAPI.fail(with: URLError(.cannotConnectToHost))
        let page = try await rig.api.allChanges(since: 0)
        #expect(page.feedId == feed)
        #expect(await rig.homeAPI.calls == ["changes"])
        #expect(await rig.awayAPI.calls == ["changes"])
    }

    @Test(arguments: [
        OpenJournalAPIError.unauthorized, .conflict(currentRevision: 3), .exists, .http(500), .invalidResponse,
    ])
    func serverAnswersAreNotRetried(_ error: OpenJournalAPIError) async throws {
        let rig = Rig()
        await rig.homeAPI.fail(with: error)
        await #expect(throws: error) { _ = try await rig.api.putEntry(id: UUID(), revision: 2, blob: Data([1])) }
        #expect(await rig.awayAPI.calls.isEmpty)
        // The server answered, so home stays in use.
        #expect(await rig.selector.lastChoice == home)
    }

    @Test func cancelledIsNotRetried() async throws {
        let rig = Rig()
        await rig.homeAPI.fail(with: URLError(.cancelled))
        await #expect(throws: URLError(.cancelled)) { _ = try await rig.api.allChanges(since: 0) }
        await rig.homeAPI.fail(with: CancellationError())
        await #expect(throws: CancellationError.self) { _ = try await rig.api.allChanges(since: 0) }
        #expect(await rig.awayAPI.calls.isEmpty)
        #expect(await rig.selector.lastChoice == home)
    }

    @Test func awayFailuresAreNotRetried() async throws {
        let rig = Rig(homeAnswers: false)
        await rig.awayAPI.fail(with: URLError(.notConnectedToInternet))
        await #expect(throws: URLError(.notConnectedToInternet)) {
            _ = try await rig.api.putEntry(id: UUID(), revision: 1, blob: Data([1]))
        }
        #expect(await rig.awayAPI.calls == ["put"])
        #expect(await rig.homeAPI.calls.isEmpty)

        let noHome = Rig(home: nil)
        await noHome.awayAPI.fail(with: URLError(.timedOut))
        await #expect(throws: URLError(.timedOut)) { _ = try await noHome.api.allChanges(since: 0) }
        #expect(await noHome.awayAPI.calls == ["changes"])
        #expect(await noHome.probe.calls.isEmpty)
    }

    @Test func failedRetryThrowsTheAwayError() async throws {
        let rig = Rig()
        await rig.homeAPI.fail(with: URLError(.timedOut))
        await rig.awayAPI.fail(with: OpenJournalAPIError.unauthorized)
        await #expect(throws: OpenJournalAPIError.unauthorized) { _ = try await rig.api.allChanges(since: 0) }
        #expect(await rig.homeAPI.calls == ["changes"])
        #expect(await rig.awayAPI.calls == ["changes"])
    }
}

extension StubbedNetworkTests {
    @Suite struct HealthProbeTests {
        @Test func openJournalHealth() async throws {
            var session = StubURLProtocol.install { _ in StubResponse(status: 200, json: #"{"ok":true,"version":"1.0"}"#) }
            #expect(await HealthProbe.openJournal(session: session)(URL(string: "http://journal.local:8097")!))
            let request = StubURLProtocol.requests[0]
            #expect(request.method == "GET")
            #expect(request.url.absoluteString == "http://journal.local:8097/v1/health")
            #expect(request.header("Authorization") == nil)

            session = StubURLProtocol.install { _ in StubResponse(status: 200, json: #"{"ok":true,"version":"1.0"}"#) }
            #expect(await HealthProbe.openJournal(session: session)(URL(string: "https://h/openjournal/")!))
            #expect(StubURLProtocol.requests[0].url.absoluteString == "https://h/openjournal/v1/health")

            let failures: [StubResponse] = [
                StubResponse(status: 200, json: #"{"ok":false}"#),
                StubResponse(status: 200, json: #"{"res":"pong"}"#),
                StubResponse(status: 200, body: Data("<html>".utf8)),
                StubResponse(status: 500, json: #"{"error":"internal"}"#),
                StubResponse(status: 404, body: Data("page not found".utf8)),
                .failure(.cannotFindHost),
            ]
            for response in failures {
                session = StubURLProtocol.install { _ in response }
                #expect(!(await HealthProbe.openJournal(session: session)(URL(string: "http://journal.local:8097")!)))
            }
        }

        @Test func immichPing() async throws {
            var session = StubURLProtocol.install { _ in StubResponse(status: 200, json: #"{"res":"pong"}"#) }
            #expect(await HealthProbe.immich(session: session)(URL(string: "http://photos.local:2283")!))
            let request = StubURLProtocol.requests[0]
            #expect(request.method == "GET")
            #expect(request.url.absoluteString == "http://photos.local:2283/api/server/ping")
            // The ping is public: the API key is not sent.
            #expect(request.header("x-api-key") == nil)

            session = StubURLProtocol.install { _ in StubResponse(status: 200, json: #"{"res":"pong"}"#) }
            #expect(await HealthProbe.immich(session: session)(URL(string: "https://h/photos/api/")!))
            #expect(StubURLProtocol.requests[0].url.absoluteString == "https://h/photos/api/server/ping")

            let failures: [StubResponse] = [
                StubResponse(status: 200, json: #"{"res":"nope"}"#),
                StubResponse(status: 200, json: #"{"ok":true}"#),
                StubResponse(status: 401, json: #"{"message":"no"}"#),
                .failure(.timedOut),
            ]
            for response in failures {
                session = StubURLProtocol.install { _ in response }
                #expect(!(await HealthProbe.immich(session: session)(URL(string: "http://photos.local:2283")!)))
            }
        }

        @Test func immichEndpointRetriesOnAway() async throws {
            let homeURL = URL(string: "http://photos.local:2283")!
            let awayURL = URL(string: "https://photos.example.com")!
            let session = StubURLProtocol.install { request in
                if request.url.host() == "photos.local" {
                    // The ping answers, then the real request fails in transport (the user walked out of range).
                    return request.url.path() == "/api/server/ping"
                        ? StubResponse(status: 200, json: #"{"res":"pong"}"#) : .failure(.networkConnectionLost)
                }
                return StubResponse(status: 200, json: #"{"major":3,"minor":0,"patch":1}"#)
            }
            let selector = EndpointSelector(away: awayURL, home: homeURL, probe: HealthProbe.immich(session: session))
            let endpoint = ImmichEndpoint(selector: selector, apiKey: "k", session: session)
            #expect(await endpoint.client().thumbnailRequest(id: "a", size: .thumbnail).url?.host() == "photos.local")
            let version = try await endpoint.perform { try await $0.serverVersion() }
            #expect(version == "3.0.1")
            #expect(StubURLProtocol.requests.map(\.url.absoluteString) == [
                "http://photos.local:2283/api/server/ping",
                "http://photos.local:2283/api/server/version",
                "https://photos.example.com/api/server/version",
            ])
            #expect(StubURLProtocol.requests.dropFirst().allSatisfy { $0.header("x-api-key") == "k" })
            // Media requests now use the away address too.
            let thumbnail = await endpoint.client().thumbnailRequest(id: "a", size: .thumbnail)
            #expect(thumbnail.url?.absoluteString == "https://photos.example.com/api/assets/a/thumbnail?size=thumbnail")
        }
    }
}

struct HealthProbeTimeoutTests {
    @Test func slowProbeGivesUp() async {
        let start = ContinuousClock.now
        let answer = await HealthProbe.withTimeout(.milliseconds(50)) {
            try? await Task.sleep(for: .seconds(30))
            return true
        }
        #expect(!answer)
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await HealthProbe.withTimeout(.seconds(5)) { true })
        #expect(HealthProbe.timeout == .milliseconds(1500))
    }
}

extension StubbedNetworkTests {
    /// A pull of many pages stops when the address in use changes between pages (the network changed).
    @Suite struct FailoverPagingTests {
        @Test func pullStopsWhenTheAddressChanges() async throws {
            let home = URL(string: "http://journal.local:8097")!
            let away = URL(string: "https://journal.example.com")!
            let network = NetworkGeneration()
            let answers = FakeProbe(answer: true)
            let page1 = #"{"changes":[],"cursor":5,"feedId":"\#(feed)","more":true}"#
            let session = StubURLProtocol.install { request in
                // The iPhone leaves home while the first page is on its way.
                network.advance()
                return StubResponse(status: 200, json: page1)
            }
            let selector = EndpointSelector(away: away, home: home, probe: { await answers.probe($0) }, network: network)
            let api = FailoverJournalAPI(selector: selector, token: "t", session: session)
            #expect(await selector.current() == home)
            await answers.setAnswer(false)
            await #expect(throws: OpenJournalAPIError.addressChanged) { _ = try await api.allChanges(since: 0) }
            // One page from home, then no second page from anywhere.
            #expect(StubURLProtocol.requests.map(\.url) == [URL(string: "http://journal.local:8097/v1/changes?since=0&limit=200")!])
            #expect(await selector.current() == away)
        }

        @Test func pagedPullStopsWhenTheAddressChanges() async throws {
            let home = URL(string: "http://journal.local:8097")!
            let away = URL(string: "https://journal.example.com")!
            let network = NetworkGeneration()
            let answers = FakeProbe(answer: true)
            let page1 = #"{"changes":[],"cursor":5,"feedId":"\#(feed)","more":true}"#
            let session = StubURLProtocol.install { request in
                // The iPhone leaves home while the first page is on its way.
                network.advance()
                return StubResponse(status: 200, json: page1)
            }
            let selector = EndpointSelector(away: away, home: home, probe: { await answers.probe($0) }, network: network)
            let api = FailoverJournalAPI(selector: selector, token: "t", session: session)
            #expect(await selector.current() == home)
            await answers.setAnswer(false)
            await #expect(throws: OpenJournalAPIError.addressChanged) { _ = try await api.changePages(since: 0) }
            // One page from home, then no second page from anywhere.
            #expect(StubURLProtocol.requests.map(\.url) == [URL(string: "http://journal.local:8097/v1/changes?since=0&limit=200")!])
            #expect(await selector.current() == away)
        }

        @Test func pullGoesOnWhileTheAddressStays() async throws {
            let away = URL(string: "https://journal.example.com")!
            let pages = [
                #"{"changes":[],"cursor":5,"feedId":"\#(feed)","more":true}"#,
                #"{"changes":[],"cursor":9,"feedId":"\#(feed)","more":false}"#,
            ]
            let session = StubURLProtocol.install { request in
                StubResponse(status: 200, json: request.url.query()?.contains("since=0") == true ? pages[0] : pages[1])
            }
            let selector = EndpointSelector(away: away, home: nil, probe: { _ in true })
            let api = FailoverJournalAPI(selector: selector, token: "t", session: session)
            #expect(try await api.allChanges(since: 0).cursor == 9)
            #expect(StubURLProtocol.requests.count == 2)
        }
    }
}
