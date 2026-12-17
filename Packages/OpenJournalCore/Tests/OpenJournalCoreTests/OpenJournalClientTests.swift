import Foundation
import Testing

@testable import OpenJournalCore

private let base = URL(string: "http://localhost:8080")!

private func b64(_ bytes: [UInt8]) -> String { Data(bytes).base64EncodedString() }

private let feed = "0123456789abcdef0123456789abcdef"

/// Parent suite for every test that uses the global `StubURLProtocol`. `.serialized` on the parent
/// stops its child suites from running at the same time.
@Suite(.serialized) struct StubbedNetworkTests {}

extension StubbedNetworkTests {
@Suite struct OpenJournalClientTests {
    @Test func mapsConflictBody() async throws {
        let session = StubURLProtocol.install { _ in
            StubResponse(status: 409, json: #"{"error":"conflict","currentRevision":4}"#)
        }
        let client = OpenJournalClient(baseURL: base, token: "t", session: session)
        await #expect(throws: OpenJournalAPIError.conflict(currentRevision: 4)) {
            _ = try await client.putEntry(id: UUID(), revision: 2, blob: Data([1]))
        }
    }

    @Test func mapsOtherErrors() async throws {
        let cases: [(Int, String, OpenJournalAPIError)] = [
            (400, #"{"error":"bad_request"}"#, .badRequest),
            (401, #"{"error":"unauthorized"}"#, .unauthorized),
            (403, #"{"error":"invalid_invite"}"#, .invalidInvite),
            (404, #"{"error":"not_found"}"#, .notFound),
            (409, #"{"error":"exists"}"#, .exists),
            (413, #"{"error":"too_large"}"#, .tooLarge),
            (429, #"{"error":"pairing_locked"}"#, .pairingLocked),
            (500, #"{"error":"internal"}"#, .http(500)),
            (404, "page not found", .http(404)),
            (405, "Method Not Allowed", .http(405)),
        ]
        for (status, body, expected) in cases {
            let session = StubURLProtocol.install { _ in StubResponse(status: status, json: body) }
            let client = OpenJournalClient(baseURL: base, token: "t", session: session)
            await #expect(throws: expected) { _ = try await client.attachment(id: UUID()) }
        }
    }

    @Test func baseURLKeepsPathPrefix() async throws {
        let cases = [
            ("https://h", "https://h/v1/health"),
            ("https://h/", "https://h/v1/health"),
            ("https://h/openjournal", "https://h/openjournal/v1/health"),
            ("https://h/openjournal/", "https://h/openjournal/v1/health"),
            ("https://h:8096/a/b/", "https://h:8096/a/b/v1/health"),
        ]
        for (input, expected) in cases {
            let session = StubURLProtocol.install { _ in StubResponse(status: 200, json: #"{"ok":true,"version":"1"}"#) }
            let client = OpenJournalClient(baseURL: URL(string: input)!, token: nil, session: session)
            _ = try await client.health()
            #expect(StubURLProtocol.requests[0].url.absoluteString == expected, "input \(input)")
        }
        let session = StubURLProtocol.install { _ in
            StubResponse(status: 200, json: #"{"changes":[],"cursor":3,"feedId":"0123456789abcdef0123456789abcdef","more":false}"#)
        }
        let client = OpenJournalClient(baseURL: URL(string: "https://h/openjournal/")!, token: "t", session: session)
        _ = try await client.changes(since: 3)
        #expect(StubURLProtocol.requests[0].url.absoluteString == "https://h/openjournal/v1/changes?since=3&limit=200")
    }

    @Test func limitsMatchTheServer() {
        #expect(OpenJournalLimits.maxEntryBlobBytes == 1 << 20)
        #expect(OpenJournalLimits.maxAttachmentBytes == 50 << 20)
        #expect(OpenJournalLimits.maxJSONBodyBytes == 2 << 20)
    }

    @Test func oversizedUploadsFailBeforeSending() async throws {
        let session = StubURLProtocol.install { _ in
            StubResponse(status: 200, json: #"{"feedId":"0123456789abcdef0123456789abcdef","revision":1,"seq":1}"#)
        }
        let client = OpenJournalClient(baseURL: base, token: "t", session: session)
        await #expect(throws: OpenJournalAPIError.tooLarge) {
            _ = try await client.putEntry(id: UUID(), revision: 1, blob: Data(count: OpenJournalLimits.maxEntryBlobBytes + 1))
        }
        await #expect(throws: OpenJournalAPIError.tooLarge) {
            try await client.putAttachment(id: UUID(), data: Data(count: OpenJournalLimits.maxAttachmentBytes + 1))
        }
        #expect(StubURLProtocol.requests.isEmpty)
        // A blob of exactly the limit is sent.
        _ = try await client.putEntry(id: UUID(), revision: 1, blob: Data(count: OpenJournalLimits.maxEntryBlobBytes))
        #expect(StubURLProtocol.requests.count == 1)
    }

    @Test func keyringNotFoundIsNil() async throws {
        let session = StubURLProtocol.install { _ in StubResponse(status: 404, json: #"{"error":"not_found"}"#) }
        let client = OpenJournalClient(baseURL: base, token: "t", session: session)
        #expect(try await client.keyring() == nil)
    }

    @Test func sendsBearerToken() async throws {
        let session = StubURLProtocol.install { req in
            if req.url.path == "/v1/health" { return StubResponse(status: 200, json: #"{"ok":true,"version":"1.2"}"#) }
            if req.url.path == "/v1/pair" {
                return StubResponse(status: 201, json: #"{"deviceId":"0123456789abcdef0123456789abcdef","token":"tok"}"#)
            }
            return StubResponse(status: 404, json: #"{"error":"not_found"}"#)
        }
        let client = OpenJournalClient(baseURL: base, token: "secret", session: session)
        _ = try await client.keyring()
        #expect(StubURLProtocol.requests[0].header("Authorization") == "Bearer secret")

        #expect(try await client.health() == "1.2")
        let result = try await client.pair(code: "ABCD", deviceName: "Phone")
        #expect(result.deviceId == "0123456789abcdef0123456789abcdef")
        #expect(result.token == "tok")
        let reqs = StubURLProtocol.requests
        #expect(reqs[1].header("Authorization") == nil)
        #expect(reqs[2].header("Authorization") == nil)
        #expect(reqs[2].method == "POST")
        let pairBody = try JSONSerialization.jsonObject(with: reqs[2].body) as? [String: String]
        #expect(pairBody == ["code": "ABCD", "deviceName": "Phone"])
    }

    @Test func allChangesFollowsCursor() async throws {
        let a = UUID(), b = UUID()
        let session = StubURLProtocol.install { req in
            let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)!.queryItems ?? []
            let since = q.first { $0.name == "since" }?.value
            if since == "0" {
                return StubResponse(
                    status: 200,
                    json: """
                        {"changes":[{"id":"\(a.uuidString.lowercased())","revision":1,"seq":1,"blob":"\(b64([1]))"},\
                        {"id":"\(b.uuidString.lowercased())","revision":1,"seq":2,"blob":"\(b64([2]))"}],"cursor":2,"feedId":"\(feed)","more":true}
                        """)
            }
            return StubResponse(
                status: 200,
                json: """
                    {"changes":[{"id":"\(a.uuidString.lowercased())","revision":2,"seq":3,"blob":"\(b64([3]))"}],"cursor":3,"feedId":"\(feed)","more":false}
                    """)
        }
        let client = OpenJournalClient(baseURL: base, token: "t", session: session)
        let result = try await client.allChanges(since: 0)
        #expect(result.changes.map(\.seq) == [1, 2, 3])
        #expect(result.changes.map(\.id) == [a, b, a])
        #expect(result.changes.map(\.revision) == [1, 1, 2])
        #expect(result.changes[2].blob == Data([3]))
        #expect(result.cursor == 3)
        #expect(result.feedId == feed)
        let sinces = StubURLProtocol.requests.map { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)!.query }
        #expect(sinces == ["since=0&limit=200", "since=2&limit=200"])
    }

    @Test func allChangesStopsOnStuckCursor() async throws {
        let session = StubURLProtocol.install { _ in
            StubResponse(status: 200, json: #"{"changes":[],"cursor":5,"feedId":"0123456789abcdef0123456789abcdef","more":true}"#)
        }
        let client = OpenJournalClient(baseURL: base, token: "t", session: session)
        await #expect(throws: OpenJournalAPIError.invalidResponse) { _ = try await client.allChanges(since: 5) }
        #expect(StubURLProtocol.requests.count == 1)
    }

    @Test func allChangesStopsWhenFeedIDChanges() async throws {
        // A restore between two pages would mix two feeds: the sync must start again.
        let session = StubURLProtocol.install { req in
            let q = URLComponents(url: req.url, resolvingAgainstBaseURL: false)!.queryItems ?? []
            let page =
                q.first { $0.name == "since" }?.value == "0"
                ? #"{"changes":[],"cursor":1,"feedId":"0123456789abcdef0123456789abcdef","more":true}"#
                : #"{"changes":[],"cursor":2,"feedId":"fedcba9876543210fedcba9876543210","more":false}"#
            return StubResponse(status: 200, json: page)
        }
        let client = OpenJournalClient(baseURL: base, token: "t", session: session)
        await #expect(throws: OpenJournalAPIError.invalidResponse) { _ = try await client.allChanges(since: 0) }
        #expect(StubURLProtocol.requests.count == 2)
    }

    @Test func changesPageHasFeedID() async throws {
        let session = StubURLProtocol.install { _ in
            StubResponse(status: 200, json: #"{"changes":[],"cursor":7,"feedId":"0123456789abcdef0123456789abcdef","more":false}"#)
        }
        let client = OpenJournalClient(baseURL: base, token: "t", session: session)
        let page = try await client.changes(since: 7)
        #expect(page.feedId == feed)
        #expect(page.cursor == 7)
    }

    @Test func rejectsMalformedChangeID() async throws {
        let session = StubURLProtocol.install { _ in
            StubResponse(
                status: 200,
                json: #"{"changes":[{"id":"nope","revision":1,"seq":1,"blob":"AQ=="}],"cursor":1,"feedId":"0123456789abcdef0123456789abcdef","more":false}"#)
        }
        let client = OpenJournalClient(baseURL: base, token: "t", session: session)
        await #expect(throws: DecodingError.self) { _ = try await client.changes(since: 0) }
    }

    @Test func lowercaseIDsOnWire() async throws {
        let id = UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!
        let session = StubURLProtocol.install { req in
            if req.url.path.hasPrefix("/v1/entries/") {
                return StubResponse(status: 200, json: #"{"feedId":"0123456789abcdef0123456789abcdef","revision":1,"seq":9}"#)
            }
            return StubResponse(status: 201)
        }
        let client = OpenJournalClient(baseURL: base, token: "t", session: session)
        #expect(try await client.putEntry(id: id, revision: 1, blob: Data([7, 8])) == PutResult(seq: 9, feedId: feed))
        try await client.putAttachment(id: id, data: Data([1, 2, 3]))
        let reqs = StubURLProtocol.requests
        #expect(reqs[0].url.path == "/v1/entries/3f2504e0-4f89-41d3-9a0c-0305e82c3301")
        #expect(reqs[0].method == "PUT")
        let body = try JSONSerialization.jsonObject(with: reqs[0].body) as? [String: Any]
        #expect(body?["revision"] as? Int == 1)
        #expect(body?["blob"] as? String == Data([7, 8]).base64EncodedString())
        #expect(reqs[1].url.path == "/v1/attachments/3f2504e0-4f89-41d3-9a0c-0305e82c3301")
        #expect(reqs[1].body == Data([1, 2, 3]))
    }
}
}
