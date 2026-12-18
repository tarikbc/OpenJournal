import Foundation
import Testing

@testable import OpenJournalCore

private let feed = "0123456789abcdef0123456789abcdef"
private let evil = URL(string: "https://evil.example.net/steal")!

struct RedirectOriginTests {
    @Test func sameOriginRule() {
        func same(_ a: String, _ b: String) -> Bool {
            RedirectGuard.isSameOrigin(URL(string: a)!, URL(string: b)!)
        }
        #expect(same("https://h.example.com/a", "https://H.EXAMPLE.com/b?c=1"))
        #expect(same("https://h.example.com/a", "https://h.example.com:443/b"))
        #expect(same("http://h.local/a", "http://h.local:80/b"))
        #expect(same("http://h.local:8097/a", "http://h.local:8097/b"))
        #expect(!same("http://h.local:8097/a", "http://h.local:8098/a"))
        #expect(!same("https://h.example.com/a", "http://h.example.com/a"))
        #expect(!same("https://h.example.com/a", "https://evil.example.net/a"))
        #expect(!same("https://h.example.com/a", "https://h.example.com.evil.net/a"))
    }
}

extension StubbedNetworkTests {
    /// A credential header must never follow a redirect off the address it was meant for.
    @Suite struct RedirectGuardTests {
        @Test func journalClientRefusesRedirectToAnotherHost() async throws {
            let session = StubURLProtocol.install { request in
                if request.url.host() == "journal.example.com" { return .redirect(to: evil) }
                return StubResponse(status: 200, json: #"{"changes":[],"cursor":0,"feedId":"\#(feed)","more":false}"#)
            }
            let client = OpenJournalClient(baseURL: URL(string: "https://journal.example.com")!, token: "t", session: session)
            await #expect(throws: OpenJournalAPIError.http(307)) { _ = try await client.allChanges(since: 0) }
            #expect(StubURLProtocol.requests.map { $0.url.host() } == ["journal.example.com"])
        }

        @Test func journalClientRefusesRedirectToAnotherPortOrScheme() async throws {
            let targets = [
                URL(string: "https://journal.example.com:8443/v1/keyring")!,
                URL(string: "http://journal.example.com/v1/keyring")!,
            ]
            for target in targets {
                let session = StubURLProtocol.install { request in
                    request.url == target
                        ? StubResponse(status: 404, json: #"{"error":"not_found"}"#) : .redirect(to: target, status: 308)
                }
                let client = OpenJournalClient(
                    baseURL: URL(string: "https://journal.example.com")!, token: "t", session: session)
                await #expect(throws: OpenJournalAPIError.http(308)) { _ = try await client.keyring() }
                #expect(StubURLProtocol.requests.count == 1, "\(target)")
            }
        }

        @Test func sameOriginRedirectIsFollowed() async throws {
            let moved = URL(string: "https://journal.example.com/v1/health-moved")!
            let session = StubURLProtocol.install { request in
                request.url == moved
                    ? StubResponse(status: 200, json: #"{"ok":true,"version":"9"}"#) : .redirect(to: moved, status: 308)
            }
            let client = OpenJournalClient(baseURL: URL(string: "https://journal.example.com")!, token: nil, session: session)
            #expect(try await client.health() == "9")
            #expect(StubURLProtocol.requests.map(\.url) == [URL(string: "https://journal.example.com/v1/health")!, moved])
        }

        @Test func immichClientRefusesRedirectToAnotherHost() async throws {
            let session = StubURLProtocol.install { request in
                if request.url.host() == "photos.example.com" { return .redirect(to: evil) }
                return StubResponse(status: 200, json: #"{"major":3,"minor":0,"patch":1}"#)
            }
            let client = ImmichClient(baseURL: URL(string: "https://photos.example.com")!, apiKey: "k", session: session)
            await #expect(throws: ImmichError.http(307)) { _ = try await client.serverVersion() }
            #expect(StubURLProtocol.requests.map { $0.url.host() } == ["photos.example.com"])
        }

        @Test func failoverClientsRefuseRedirects() async throws {
            let session = StubURLProtocol.install { request in
                if request.url.host() == "journal.example.com" { return .redirect(to: evil) }
                return StubResponse(status: 200, json: #"{"feedId":"\#(feed)","seq":1}"#)
            }
            let selector = EndpointSelector(away: URL(string: "https://journal.example.com")!, home: nil, probe: { _ in true })
            let api = FailoverJournalAPI(selector: selector, token: "t", session: session)
            await #expect(throws: OpenJournalAPIError.http(307)) {
                _ = try await api.putEntry(id: UUID(), revision: 1, blob: Data([1]))
            }
            #expect(StubURLProtocol.requests.map { $0.url.host() } == ["journal.example.com"])
        }

        /// Media requests (thumbnails, playback) carry the API key: load them through the guard.
        @Test func mediaRequestsThroughTheGuard() async throws {
            let session = StubURLProtocol.install { request in
                request.url.host() == "photos.example.com" ? .redirect(to: evil) : StubResponse(status: 200, body: Data([1]))
            }
            let client = ImmichClient(baseURL: URL(string: "https://photos.example.com")!, apiKey: "k", session: session)
            let (_, response) = try await session.data(
                for: client.thumbnailRequest(id: "a", size: .preview), delegate: RedirectGuard.sameOrigin)
            #expect((response as? HTTPURLResponse)?.statusCode == 307)
            #expect(StubURLProtocol.requests.map { $0.url.host() } == ["photos.example.com"])
        }
    }
}
