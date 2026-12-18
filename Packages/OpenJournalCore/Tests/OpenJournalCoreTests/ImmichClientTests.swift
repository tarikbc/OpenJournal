import Foundation
import Testing

@testable import OpenJournalCore

private let base = URL(string: "https://h")!
private let emptyPage = #"{"albums":{},"assets":{"items":[],"nextCursor":null,"count":0,"total":0,"facets":[]}}"#

private func item(_ id: String, local: String, trashed: Bool = false, type: String = "IMAGE", checksum: String? = nil) -> String {
    #"{"id":"\#(id)","type":"\#(type)","localDateTime":"\#(local)","fileCreatedAt":"2026-12-16T13:00:00.000Z","checksum":"\#(checksum ?? id)","width":null,"height":null,"duration":0,"livePhotoVideoId":null,"isTrashed":\#(trashed)}"#
}

private func page(_ items: [String], next: String? = nil) -> String {
    let cursor = next.map { "\"\($0)\"" } ?? "null"
    return #"{"albums":{},"assets":{"items":[\#(items.joined(separator: ","))],"nextCursor":\#(cursor),"count":\#(items.count),"total":\#(items.count),"facets":[]}}"#
}

private func json(_ data: Data) throws -> NSDictionary {
    try JSONSerialization.jsonObject(with: data) as! NSDictionary
}

extension StubbedNetworkTests {
    @Suite struct ImmichClientTests {
        @Test func daySearchBodyIsExact() async throws {
            let session = StubURLProtocol.install { _ in StubResponse(status: 200, json: emptyPage) }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            _ = try await client.assets(on: DayWindow(day: "2026-12-16"))
            let req = StubURLProtocol.requests[0]
            #expect(req.method == "POST")
            #expect(req.url.absoluteString == "https://h/api/search/metadata")
            #expect(req.header("x-api-key") == "k")
            let expected: NSDictionary = [
                "size": 250, "withExif": true,
                "filter": [
                    "takenAt": ["gte": "2026-12-15T10:00:00.000Z", "lt": "2026-12-17T12:00:00.000Z"],
                    "type": ["in": ["IMAGE", "VIDEO"]],
                    "visibility": ["in": ["timeline", "archive"]],
                ],
                "orderBy": ["field": "localDateTime", "direction": "asc"],
            ]
            #expect(try json(req.body) == expected)
        }

        @Test func followsNextCursor() async throws {
            let session = StubURLProtocol.install { req in
                let cursor = (try? json(req.body))?["cursor"] as? String
                if cursor == nil {
                    return StubResponse(status: 200, json: page([item("a", local: "2026-12-16T09:00:00.000Z")], next: "c2"))
                }
                return StubResponse(status: 200, json: page([item("b", local: "2026-12-16T08:00:00.000Z")]))
            }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            let assets = try await client.assets(on: DayWindow(day: "2026-12-16"))
            #expect(assets.map(\.id) == ["b", "a"])  // ordered by localDateTime
            #expect(StubURLProtocol.requests.count == 2)
            #expect(try json(StubURLProtocol.requests[0].body)["cursor"] == nil)
            #expect(try json(StubURLProtocol.requests[1].body)["cursor"] as? String == "c2")
        }

        @Test func repeatedCursorThrows() async throws {
            let session = StubURLProtocol.install { _ in
                StubResponse(status: 200, json: page([item("a", local: "2026-12-16T09:00:00.000Z")], next: "same"))
            }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            await #expect(throws: ImmichError.invalidResponse) { _ = try await client.assets(on: DayWindow(day: "2026-12-16")) }
            #expect(StubURLProtocol.requests.count == 2)
        }

        @Test func emptyPageWithCursorThrows() async throws {
            let session = StubURLProtocol.install { _ in StubResponse(status: 200, json: page([], next: "c")) }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            await #expect(throws: ImmichError.invalidResponse) { _ = try await client.assets(on: DayWindow(day: "2026-12-16")) }
            #expect(StubURLProtocol.requests.count == 1)
        }

        @Test func dayFiltersTrashedOutsideWindowAndUnknownTypes() async throws {
            let items = [
                item("keep", local: "2026-12-16T10:00:00.000Z"),
                item("trashed", local: "2026-12-16T11:00:00.000Z", trashed: true),
                item("nextday", local: "2026-12-17T00:10:00.000Z"),
                item("audio", local: "2026-12-16T12:00:00.000Z", type: "AUDIO"),
            ]
            let session = StubURLProtocol.install { _ in StubResponse(status: 200, json: page(items)) }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            #expect(try await client.assets(on: DayWindow(day: "2026-12-16")).map(\.id) == ["keep"])
        }

        @Test func decodesFixture() async throws {
            let url = try #require(Bundle.module.url(forResource: "search-day", withExtension: "json", subdirectory: "Fixtures"))
            let body = try Data(contentsOf: url)
            let session = StubURLProtocol.install { _ in StubResponse(status: 200, headers: ["Content-Type": "application/json"], body: body) }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            let assets = try await client.assets(on: DayWindow(day: "2026-12-16"))
            #expect(assets.map(\.type) == [.image, .video])  // the AUDIO item is dropped
            let a = assets[0]
            #expect(a.checksum == "jyaUAg4MAaCWN2MXmK+Z6g+APd4=")
            #expect(a.fileCreatedAt == ISO8601DateFormatter().date(from: "2026-12-16T13:54:22Z"))
            #expect(a.width == 4032 && a.height == 3024)
            #expect(a.livePhotoVideoId == "22222222-2222-4222-8222-222222222222")
            #expect(a.latitude == -23.55 && a.longitude == -46.63)
            #expect(a.city == "São Paulo" && a.country == "Brazil" && a.timeZone == "America/Sao_Paulo")
            let v = assets[1]  // no exifInfo, no fractional seconds in fileCreatedAt
            #expect(v.latitude == nil && v.city == nil && v.timeZone == nil)
            #expect(v.fileCreatedAt == ISO8601DateFormatter().date(from: "2026-12-16T15:00:00Z"))
            #expect(v.livePhotoVideoId == nil && v.duration == 12000)
        }

        @Test func assetRoundTripsThroughCodable() async throws {
            let url = try #require(Bundle.module.url(forResource: "search-day", withExtension: "json", subdirectory: "Fixtures"))
            let session = StubURLProtocol.install { _ in StubResponse(status: 200, headers: [:], body: (try? Data(contentsOf: url)) ?? Data()) }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            let a = try await client.assets(on: DayWindow(day: "2026-12-16"))[0]
            #expect(try JSONDecoder().decode(ImmichAsset.self, from: JSONEncoder().encode(a)) == a)
        }

        @Test func checksumLookupBatches() async throws {
            let session = StubURLProtocol.install { req in
                let ins = ((try? json(req.body))?["filter"] as? [String: Any])?["checksum"] as? [String: [String]]
                let items = (ins?["in"] ?? []).prefix(2).map { item("id-\($0)", local: "2026-12-16T10:00:00.000Z", checksum: $0) }
                return StubResponse(status: 200, json: page(Array(items)))
            }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            let sums = (0..<250).map { "sum\($0)" }
            let found = try await client.assets(withChecksums: sums)
            #expect(StubURLProtocol.requests.count == 3)
            let sizes = try StubURLProtocol.requests.map { (try json($0.body)["filter"] as! [String: Any])["checksum"] as! [String: [String]] }.map { $0["in"]!.count }
            #expect(sizes == [100, 100, 50])
            let first = try json(StubURLProtocol.requests[0].body)
            #expect(first["size"] as? Int == 1000)
            let filter = first["filter"] as! [String: Any]
            #expect(filter["takenAt"] == nil)
            #expect((filter["type"] as! [String: [String]])["in"] == ["IMAGE", "VIDEO"])
            #expect((filter["visibility"] as! [String: [String]])["in"] == ["timeline", "archive"])
            #expect(Set(found.keys) == ["sum0", "sum1", "sum100", "sum101", "sum200", "sum201"])
            #expect(found["sum0"]?.id == "id-sum0")
        }

        @Test func checksumLookupSkipsTrashedAndUnrequested() async throws {
            let items = [
                item("a", local: "2026-12-16T10:00:00.000Z", checksum: "A"),
                item("b", local: "2026-12-16T10:00:00.000Z", trashed: true, checksum: "B"),
                item("c", local: "2026-12-16T10:00:00.000Z", checksum: "C"),
            ]
            let session = StubURLProtocol.install { _ in StubResponse(status: 200, json: page(items)) }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            #expect(try await client.assets(withChecksums: ["A", "B"]).keys.sorted() == ["A"])
        }

        @Test func assetMissingIsNil() async throws {
            for status in [404, 400] {
                let session = StubURLProtocol.install { _ in StubResponse(status: status, json: #"{"message":"x"}"#) }
                let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
                #expect(try await client.asset(id: "nope") == nil)
            }
        }

        @Test func mapsErrors() async throws {
            let cases: [(Int, ImmichError)] = [(401, .unauthorized), (403, .forbidden), (500, .http(500)), (404, .http(404))]
            for (status, expected) in cases {
                let session = StubURLProtocol.install { _ in StubResponse(status: status, json: "{}") }
                let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
                await #expect(throws: expected) { _ = try await client.serverVersion() }
            }
            let session = StubURLProtocol.install { _ in StubResponse(status: 403, json: "{}") }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            await #expect(throws: ImmichError.forbidden) { _ = try await client.asset(id: "x") }
        }

        @Test func serverVersionString() async throws {
            let session = StubURLProtocol.install { _ in StubResponse(status: 200, json: #"{"major":3,"minor":4,"patch":3}"#) }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            #expect(try await client.serverVersion() == "3.4.3")
            #expect(StubURLProtocol.requests[0].url.absoluteString == "https://h/api/server/version")
        }

        @Test func mediaRequests() async {
            let client = ImmichClient(baseURL: base, apiKey: "secret")
            let t = client.thumbnailRequest(id: "abc", size: .preview)
            #expect(t.url?.absoluteString == "https://h/api/assets/abc/thumbnail?size=preview")
            #expect(t.value(forHTTPHeaderField: "x-api-key") == "secret")
            let p = client.playbackRequest(id: "abc")
            #expect(p.url?.absoluteString == "https://h/api/assets/abc/video/playback")
            #expect(p.value(forHTTPHeaderField: "x-api-key") == "secret")
        }

        @Test func baseURLJoining() async throws {
            let cases = [
                ("https://h", "https://h/api/server/version"),
                ("https://h/", "https://h/api/server/version"),
                ("https://h/immich", "https://h/immich/api/server/version"),
                ("https://h/immich/", "https://h/immich/api/server/version"),
                ("https://h/api", "https://h/api/server/version"),
                ("https://h/api/", "https://h/api/server/version"),
                ("https://h/immich/api", "https://h/immich/api/server/version"),
                ("https://h:2283", "https://h:2283/api/server/version"),
            ]
            for (input, expected) in cases {
                let session = StubURLProtocol.install { _ in StubResponse(status: 200, json: #"{"major":3,"minor":4,"patch":3}"#) }
                let client = ImmichClient(baseURL: URL(string: input)!, apiKey: "k", session: session)
                _ = try await client.serverVersion()
                #expect(StubURLProtocol.requests[0].url.absoluteString == expected, "input \(input)")
                #expect(client.playbackRequest(id: "x").url?.absoluteString == expected.replacingOccurrences(of: "server/version", with: "assets/x/video/playback"))
            }
        }
    }
}
