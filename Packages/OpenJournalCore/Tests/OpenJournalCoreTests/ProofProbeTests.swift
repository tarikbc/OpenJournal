import CryptoKit
import Foundation
import Testing

@testable import OpenJournalCore

private let deviceId = "0123456789abcdef0123456789abcdef"
private let token = "token-1"
private let away = URL(string: "https://journal.example.com")!
private let home = URL(string: "http://journal.local:8097")!
private let feed = "0123456789abcdef0123456789abcdef"

/// The server side of the proof, as `server/internal/api/proof.go` computes it.
private func serverProof(token: String, nonce: String, deviceId: String) -> String {
    let key = SymmetricKey(data: SHA256.hash(data: Data(token.utf8)))
    let mac = HMAC<SHA256>.authenticationCode(
        for: Data("openjournal-proof-v1|\(nonce)|\(deviceId)".utf8), using: key)
    return Data(mac).base64EncodedString()
}

private struct ProofBody: Decodable { let deviceId: String; let nonce: String }

private func proofBody(_ request: RecordedRequest) -> ProofBody? {
    try? JSONDecoder().decode(ProofBody.self, from: request.body)
}

struct ProofVectorTests {
    /// The same vector as the server's Go test: both sides compute the same proof.
    @Test func matchesTheServer() {
        #expect(
            ProofProbe.proof(token: token, nonce: "00112233445566778899aabbccddeeff", deviceId: deviceId)
                == Data(base64Encoded: "fsUE4s31y/buYUm0B0VipLi9e1Vh7nYiAq7amUx1oZo="))
    }

    @Test func noncesAreRandomHex() {
        let a = ProofProbe.makeNonce()
        let b = ProofProbe.makeNonce()
        #expect(a != b)
        for nonce in [a, b] {
            #expect(nonce.count == 32)
            #expect(nonce.allSatisfy { "0123456789abcdef".contains($0) })
        }
    }
}

extension StubbedNetworkTests {
    @Suite struct ProofProbeTests {
        @Test func validProofMarksHomeUsable() async throws {
            let session = StubURLProtocol.install { request in
                guard let body = proofBody(request) else { return StubResponse(status: 400) }
                let proof = serverProof(token: token, nonce: body.nonce, deviceId: body.deviceId)
                return StubResponse(status: 200, json: #"{"proof":"\#(proof)"}"#)
            }
            let probe = ProofProbe.openJournal(deviceId: deviceId, token: token, session: session)
            #expect(await probe(home))
            #expect(await probe(home))
            let requests = StubURLProtocol.requests
            #expect(requests.count == 2)
            for request in requests {
                #expect(request.method == "POST")
                #expect(request.url.absoluteString == "http://journal.local:8097/v1/proof")
                #expect(request.header("Authorization") == nil)
                #expect(request.header("Content-Type") == "application/json")
                #expect(proofBody(request)?.deviceId == deviceId)
                // The token never leaves the device, in any form the server could not compute itself.
                #expect(!String(decoding: request.body, as: UTF8.self).contains(token))
            }
            // A new nonce for every check.
            #expect(proofBody(requests[0])?.nonce != proofBody(requests[1])?.nonce)
        }

        @Test func anythingButAValidProofIsRefused() async throws {
            let replayed = serverProof(token: token, nonce: "00112233445566778899aabbccddeeff", deviceId: deviceId)
            let answers: [@Sendable (RecordedRequest) -> StubResponse] = [
                // A host that answers health but knows nothing of this device.
                { _ in StubResponse(status: 404, json: #"{"error":"not_found"}"#) },
                { _ in StubResponse(status: 200, json: #"{"ok":true,"version":"1"}"#) },
                // Another token's proof (another server, or a guess).
                { request in
                    let nonce = proofBody(request)?.nonce ?? ""
                    let proof = serverProof(token: "other-token", nonce: nonce, deviceId: deviceId)
                    return StubResponse(status: 200, json: #"{"proof":"\#(proof)"}"#)
                },
                // A proof recorded for another nonce.
                { _ in StubResponse(status: 200, json: #"{"proof":"\#(replayed)"}"#) },
                { _ in StubResponse(status: 200, json: #"{"proof":"not base64!"}"#) },
                { _ in StubResponse(status: 200, json: #"{"proof":""}"#) },
                { _ in StubResponse(status: 429, json: #"{"error":"rate_limited"}"#) },
                { _ in StubResponse(status: 500, json: #"{"error":"internal"}"#) },
                { _ in .failure(.timedOut) },
            ]
            for answer in answers {
                let session = StubURLProtocol.install(answer)
                #expect(!(await ProofProbe.openJournal(deviceId: deviceId, token: token, session: session)(home)))
            }
        }

        /// A host on the home network that answers health but cannot prove: home is never used, and the token never
        /// reaches it.
        @Test func impostorNeverGetsTheToken() async throws {
            let session = StubURLProtocol.install { request in
                if request.url.host() == "journal.local" {
                    return request.url.path() == "/v1/proof"
                        ? StubResponse(status: 404, json: #"{"error":"not_found"}"#)
                        : StubResponse(status: 200, json: #"{"ok":true,"version":"1"}"#)
                }
                return StubResponse(status: 200, json: #"{"changes":[],"cursor":0,"feedId":"\#(feed)","more":false}"#)
            }
            let selector = EndpointSelector(
                away: away, home: home, probe: ProofProbe.openJournal(deviceId: deviceId, token: token, session: session))
            let api = FailoverJournalAPI(selector: selector, token: token, session: session)
            _ = try await api.allChanges(since: 0)
            await selector.invalidate()
            _ = try await api.allChanges(since: 0)
            let requests = StubURLProtocol.requests
            #expect(requests.filter { $0.url.host() == "journal.local" }.map { $0.url.path() } == ["/v1/proof", "/v1/proof"])
            #expect(!requests.contains { $0.url.host() == "journal.local" && $0.header("Authorization") != nil })
            #expect(requests.filter { $0.url.host() == "journal.example.com" }.count == 2)
            #expect(requests.filter { $0.url.host() == "journal.example.com" }.allSatisfy {
                $0.header("Authorization") == "Bearer \(token)"
            })
        }

        @Test func provenHomeGetsTheCalls() async throws {
            let session = StubURLProtocol.install { request in
                if request.url.path() == "/v1/proof", let body = proofBody(request) {
                    let proof = serverProof(token: token, nonce: body.nonce, deviceId: body.deviceId)
                    return StubResponse(status: 200, json: #"{"proof":"\#(proof)"}"#)
                }
                return StubResponse(status: 200, json: #"{"changes":[],"cursor":0,"feedId":"\#(feed)","more":false}"#)
            }
            let selector = EndpointSelector(
                away: away, home: home, probe: ProofProbe.openJournal(deviceId: deviceId, token: token, session: session))
            let api = FailoverJournalAPI(selector: selector, token: token, session: session)
            _ = try await api.allChanges(since: 0)
            #expect(StubURLProtocol.requests.map(\.url.absoluteString) == [
                "http://journal.local:8097/v1/proof",
                "http://journal.local:8097/v1/changes?since=0&limit=200",
            ])
            #expect(StubURLProtocol.requests[1].header("Authorization") == "Bearer \(token)")
        }
    }
}

/// Immich cannot prove anything itself: its home address is used only on the proven OpenJournal server's host.
struct ImmichHomeRuleTests {
    private let immichAway = URL(string: "https://photos.example.com")!

    private func rig(immichHome: URL, serverProven: Bool, pingAnswers: Bool = true)
        -> (immich: EndpointSelector, pings: FakeProbe)
    {
        let proof = FakeProbe(answer: serverProven)
        let server = EndpointSelector(away: away, home: home, probe: { await proof.probe($0) })
        let pings = FakeProbe(answer: pingAnswers)
        let immich = EndpointSelector(
            away: immichAway, home: immichHome,
            probe: HealthProbe.immichOnProvenServer(server, ping: { await pings.probe($0) }))
        return (immich, pings)
    }

    @Test func sameHostAsProvenServer() async {
        let immichHome = URL(string: "http://JOURNAL.local.:2283")!
        let (immich, pings) = rig(immichHome: immichHome, serverProven: true)
        #expect(await immich.current() == immichHome)
        #expect(await pings.calls == [immichHome])
    }

    @Test func otherHostUsesAway() async {
        let (immich, pings) = rig(immichHome: URL(string: "http://photos.local:2283")!, serverProven: true)
        #expect(await immich.current() == immichAway)
        #expect(await pings.calls.isEmpty)
    }

    @Test func unprovenServerUsesAway() async {
        let (immich, pings) = rig(immichHome: URL(string: "http://journal.local:2283")!, serverProven: false)
        #expect(await immich.current() == immichAway)
        #expect(await pings.calls.isEmpty)
    }

    @Test func immichMustAnswerToo() async {
        let (immich, _) = rig(immichHome: URL(string: "http://journal.local:2283")!, serverProven: true, pingAnswers: false)
        #expect(await immich.current() == immichAway)
    }

    @Test func noServerHomeUsesAway() async {
        let server = EndpointSelector(away: away, home: nil, probe: { _ in true })
        let immich = EndpointSelector(
            away: immichAway, home: URL(string: "http://journal.local:2283")!,
            probe: HealthProbe.immichOnProvenServer(server, ping: { _ in true }))
        #expect(await immich.current() == immichAway)
    }

    @Test func hostComparison() {
        #expect(HomeAddress.sameHost(URL(string: "http://a.local:1")!, URL(string: "https://A.LOCAL.:2/x")!))
        #expect(!HomeAddress.sameHost(URL(string: "http://a.local")!, URL(string: "http://b.local")!))
        #expect(!HomeAddress.sameHost(URL(string: "http://a.local")!, URL(string: "http://a.local.example.com")!))
    }
}
