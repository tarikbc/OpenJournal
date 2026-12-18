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

// MARK: Upload helpers

private let assetId = "3f2b1c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d"

/// One part of a `multipart/form-data` body: its header lines and its bytes.
private struct FormPart {
    let headers: [String]
    let body: Data

    var text: String { String(decoding: body, as: UTF8.self) }
}

/// Splits the recorded body by the boundary of its `Content-Type` header.
private func formParts(_ request: RecordedRequest) throws -> [FormPart] {
    let type = try #require(request.header("Content-Type"))
    let prefix = "multipart/form-data; boundary="
    try #require(type.hasPrefix(prefix))
    let delimiter = Data("--\(type.dropFirst(prefix.count))".utf8)
    let crlf = Data("\r\n".utf8)
    let body = request.body
    try #require(body.starts(with: delimiter + crlf))
    try #require(body.suffix(delimiter.count + 4) == delimiter + Data("--".utf8) + crlf)
    var parts: [FormPart] = []
    var start = delimiter.count + crlf.count
    while let next = body.range(of: crlf + delimiter, in: start..<body.endIndex) {
        let part = body[start..<next.lowerBound]
        let split = try #require(part.range(of: crlf + crlf))
        let headers = String(decoding: part[part.startIndex..<split.lowerBound], as: UTF8.self)
        parts.append(FormPart(headers: headers.components(separatedBy: "\r\n"), body: Data(part[split.upperBound...])))
        start = next.upperBound + crlf.count
    }
    return parts
}

/// Bytes that look like multipart syntax, then enough pseudo-random bytes for several copy chunks.
private func awkwardBytes(count: Int = 2_500_000) -> Data {
    var data = Data([0x00, 0xFF, 0x0D, 0x0A]) + Data("--Boundary-x\r\n\r\nContent-Disposition: x\r\n".utf8)
    var x: UInt32 = 2_463_534_242
    while data.count < count {
        x ^= x << 13
        x ^= x >> 17
        x ^= x << 5
        data.append(UInt8(truncatingIfNeeded: x))
    }
    return data
}

/// A scratch folder with one export-like file in it.
private struct UploadFile {
    let folder: URL
    let url: URL

    init(name: String = "0B7A1C2D-3E4F-4A5B-8C6D-7E8F9A0B1C2D.heic", bytes: Data = Data("photo".utf8)) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("oj-upload-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent(name)
        try bytes.write(to: url)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

/// The upload body files in the temporary folder.
private func uploadBodyFiles() -> Set<String> {
    let names =
        (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? []
    return Set(names.filter { $0.hasPrefix(ImmichClient.uploadBodyPrefix) })
}

private let createdAt = ISO8601DateFormatter().date(from: "2026-03-02T18:00:00Z")!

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

        // MARK: Upload

        @Test func uploadSendsMultipartFields() async throws {
            let bytes = awkwardBytes()
            let file = try UploadFile(bytes: bytes)
            defer { file.remove() }
            let session = StubURLProtocol.install { _ in
                StubResponse(status: 201, json: #"{"id":"\#(assetId)","status":"created"}"#)
            }
            let client = ImmichClient(
                baseURL: URL(string: "https://h/immich/")!, apiKey: "upload-key", session: session)

            let result = try await client.uploadAsset(file: file.url, filename: "IMG.heic", createdAt: createdAt)

            #expect(result == ImmichUploadResult(id: assetId, isDuplicate: false))
            #expect(StubURLProtocol.requests.count == 1)
            let req = StubURLProtocol.requests[0]
            #expect(req.method == "POST")
            #expect(req.url.absoluteString == "https://h/immich/api/assets")
            #expect(req.header("x-api-key") == "upload-key")
            #expect(req.header("Accept") == "application/json")
            let parts = try formParts(req)
            try #require(parts.count == 4)
            #expect(
                parts.map(\.headers) == [
                    [#"Content-Disposition: form-data; name="fileCreatedAt""#],
                    [#"Content-Disposition: form-data; name="fileModifiedAt""#],
                    [#"Content-Disposition: form-data; name="filename""#],
                    [
                        #"Content-Disposition: form-data; name="assetData"; filename="IMG.heic""#,
                        "Content-Type: application/octet-stream",
                    ],
                ])
            #expect(
                parts.prefix(3).map(\.text) == ["2026-03-02T18:00:00.000Z", "2026-03-02T18:00:00.000Z", "IMG.heic"])
            #expect(parts[3].body == bytes)
            // No device or app name: the body outside the file holds only the four parts above.
            let fileRange = try #require(req.body.range(of: bytes))
            var outside = req.body
            outside.removeSubrange(fileRange)
            let envelope = String(decoding: outside, as: UTF8.self).lowercased()
            for word in ["device", "openjournal", "journal", "import"] { #expect(!envelope.contains(word), "\(word)") }
        }

        @Test func uploadDuplicateReturnsExistingId() async throws {
            let file = try UploadFile()
            defer { file.remove() }
            let session = StubURLProtocol.install { _ in
                StubResponse(status: 200, json: #"{"id":"\#(assetId)","status":"duplicate"}"#)
            }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            let result = try await client.uploadAsset(file: file.url, filename: "a.heic", createdAt: createdAt)
            #expect(result == ImmichUploadResult(id: assetId, isDuplicate: true))
            #expect(StubURLProtocol.requests.count == 1)
        }

        @Test func uploadWithoutPermissionThrowsForbidden() async throws {
            let file = try UploadFile()
            defer { file.remove() }
            let cases: [(Int, ImmichError)] = [
                (403, .forbidden), (401, .unauthorized), (400, .http(400)), (500, .http(500)),
            ]
            for (status, expected) in cases {
                let session = StubURLProtocol.install { _ in
                    StubResponse(status: status, json: #"{"message":"Missing required permission: asset.upload"}"#)
                }
                let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
                await #expect(throws: expected) {
                    _ = try await client.uploadAsset(file: file.url, filename: "a.heic", createdAt: createdAt)
                }
            }
        }

        @Test func uploadRefusesRedirectToOtherOrigin() async throws {
            let file = try UploadFile()
            defer { file.remove() }
            let session = StubURLProtocol.install { request in
                request.url.host() == "photos.example.com"
                    ? .redirect(to: URL(string: "https://evil.example.net/api/assets")!)
                    : StubResponse(status: 201, json: #"{"id":"\#(assetId)","status":"created"}"#)
            }
            let client = ImmichClient(
                baseURL: URL(string: "https://photos.example.com")!, apiKey: "k", session: session)
            await #expect(throws: ImmichError.http(307)) {
                _ = try await client.uploadAsset(file: file.url, filename: "a.heic", createdAt: createdAt)
            }
            #expect(StubURLProtocol.requests.map { $0.url.host() } == ["photos.example.com"])
        }

        @Test func uploadRejectsAnswerWithoutAssetId() async throws {
            let file = try UploadFile()
            defer { file.remove() }
            let answers = [
                (201, #"{"id":"not-an-id","status":"created"}"#),
                (201, #"{"id":"\#(assetId)","status":"replaced"}"#),
                (200, #"{"status":"duplicate"}"#),
                (201, "<html></html>"),
            ]
            for (status, body) in answers {
                let session = StubURLProtocol.install { _ in StubResponse(status: status, json: body) }
                let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
                await #expect(throws: ImmichError.invalidResponse, "\(body)") {
                    _ = try await client.uploadAsset(file: file.url, filename: "a.heic", createdAt: createdAt)
                }
            }
        }

        /// The quoted `filename` parameter cannot end the header; the text field keeps the name as it is.
        @Test func uploadEscapesQuotesInPartHeader() async throws {
            let file = try UploadFile()
            defer { file.remove() }
            let session = StubURLProtocol.install { _ in
                StubResponse(status: 201, json: #"{"id":"\#(assetId)","status":"created"}"#)
            }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            _ = try await client.uploadAsset(file: file.url, filename: "a\"b\r\nc.heic", createdAt: createdAt)
            let parts = try formParts(StubURLProtocol.requests[0])
            try #require(parts.count == 4)
            #expect(parts[2].text == "a\"b\r\nc.heic")
            #expect(
                parts[3].headers.first
                    == #"Content-Disposition: form-data; name="assetData"; filename="a%22b%0D%0Ac.heic""#)
        }

        @Test func uploadRemovesTempFile() async throws {
            let file = try UploadFile(bytes: awkwardBytes(count: 100_000))
            defer { file.remove() }
            let before = uploadBodyFiles()
            let replies: [StubResponse] = [
                StubResponse(status: 201, json: #"{"id":"\#(assetId)","status":"created"}"#),
                StubResponse(status: 200, json: #"{"id":"\#(assetId)","status":"duplicate"}"#),
                StubResponse(status: 403, json: "{}"),
                StubResponse(status: 201, json: "{}"),
                .failure(.networkConnectionLost),
            ]
            for reply in replies {
                // Seen from inside the request: one new body file, mode 600.
                let seen = Locked<[String: Int]>([:])
                let session = StubURLProtocol.install { _ in
                    for name in uploadBodyFiles().subtracting(before) {
                        let path = FileManager.default.temporaryDirectory.appendingPathComponent(name).path
                        let mode =
                            (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)
                        seen.mutate { $0[name] = mode?.intValue ?? -1 }
                    }
                    return reply
                }
                let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
                _ = try? await client.uploadAsset(file: file.url, filename: "a.heic", createdAt: createdAt)
                #expect(seen.value.count == 1, "\(reply.status)")
                #expect(seen.value.values.allSatisfy { $0 == 0o600 }, "\(reply.status)")
                #expect(uploadBodyFiles() == before, "\(reply.status)")
            }
            // A missing file or a folder: a POSIXError (no path in it), no request, no body file left.
            let session = StubURLProtocol.install { _ in StubResponse(status: 201, json: "{}") }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            for unreadable in [file.folder.appendingPathComponent("missing.heic"), file.folder] {
                await #expect(throws: POSIXError.self) {
                    _ = try await client.uploadAsset(file: unreadable, filename: "a.heic", createdAt: createdAt)
                }
            }
            #expect(StubURLProtocol.requests.isEmpty)
            #expect(uploadBodyFiles() == before)
        }

        /// A FIFO at the path would block a plain open until a writer comes: the open does not
        /// block, and the regular-file check refuses it.
        @Test func uploadRefusesFifoWithoutBlocking() async throws {
            let file = try UploadFile()
            defer { file.remove() }
            let fifo = file.folder.appendingPathComponent("1A2B3C4D-5E6F-4A7B-8C9D-0E1F2A3B4C5D.heic")
            #expect(mkfifo(fifo.path, 0o600) == 0)
            let session = StubURLProtocol.install { _ in StubResponse(status: 201, json: "{}") }
            let client = ImmichClient(baseURL: base, apiKey: "k", session: session)
            await #expect(throws: POSIXError(.EINVAL)) {
                _ = try await client.uploadAsset(file: fifo, filename: "a.heic", createdAt: createdAt)
            }
            #expect(StubURLProtocol.requests.isEmpty)
        }

        /// Body files a killed run left behind: only old regular files with the exact name pattern go.
        @Test func staleUploadBodiesAreRemoved() throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
                "oj-stale-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let now = Date()
            let old = now.addingTimeInterval(-7200)
            func make(_ name: String, changed: Date) throws -> URL {
                let url = folder.appendingPathComponent(name)
                try Data("body".utf8).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: changed], ofItemAtPath: url.path)
                return url
            }
            let stale = try make(ImmichClient.uploadBodyPrefix + UUID().uuidString, changed: old)
            let fresh = try make(ImmichClient.uploadBodyPrefix + UUID().uuidString, changed: now)
            let otherName = try make(ImmichClient.uploadBodyPrefix + "notes.txt", changed: old)
            let unrelated = try make("photo-\(UUID().uuidString)", changed: old)
            let staleFolder = folder.appendingPathComponent(ImmichClient.uploadBodyPrefix + UUID().uuidString)
            try FileManager.default.createDirectory(at: staleFolder, withIntermediateDirectories: false)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: staleFolder.path)
            let link = folder.appendingPathComponent(ImmichClient.uploadBodyPrefix + UUID().uuidString)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: unrelated)
            var times = [timeval](repeating: timeval(tv_sec: Int(old.timeIntervalSince1970), tv_usec: 0), count: 2)
            #expect(lutimes(link.path, &times) == 0)

            #expect(ImmichClient.removeStaleUploadBodies(in: folder, olderThan: 3600, now: now) == 1)
            let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
            #expect(!exists(stale))
            #expect(exists(fresh) && exists(otherName) && exists(unrelated) && exists(staleFolder))
            #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil)
            // A folder that cannot be listed: nothing to do.
            #expect(ImmichClient.removeStaleUploadBodies(in: folder.appendingPathComponent("missing")) == 0)
        }
    }
}

/// A value shared between the test and a stub handler.
private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value { lock.withLock { stored } }

    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
