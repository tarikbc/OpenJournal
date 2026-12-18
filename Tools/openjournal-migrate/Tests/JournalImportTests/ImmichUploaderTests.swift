import Foundation
import JournalImport
import OpenJournalCore
import Testing

// MARK: A local Immich stub

/// A canned answer of the upload stub.
private struct UploadReply: Sendable {
    var status: Int
    var body: String
    /// Fail in transport instead of answering (after the handler ran).
    var failure: URLError.Code?

    static func created(_ id: String) -> UploadReply {
        UploadReply(status: 201, body: #"{"id":"\#(id)","status":"created"}"#)
    }
    static func duplicate(_ id: String) -> UploadReply {
        UploadReply(status: 200, body: #"{"id":"\#(id)","status":"duplicate"}"#)
    }
}

/// A request as the stub saw it, with the body read from the stream.
private struct SeenRequest: Sendable {
    let url: URL
    let method: String
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// A URLProtocol stub keyed by host, so it never shares a handler with a test that runs in
/// parallel. No request leaves the process.
private final class UploadStub: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (SeenRequest) -> UploadReply

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var log: [String: [SeenRequest]] = [:]

    /// A client for a fresh stub host whose requests go to `handler`.
    static func client(apiKey: String = "upload-key", _ handler: @escaping Handler) -> (
        host: String, client: ImmichClient
    ) {
        let host = "immich-\(UUID().uuidString.lowercased()).test"
        lock.withLock {
            handlers[host] = handler
            log[host] = []
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadStub.self]
        let client = ImmichClient(
            baseURL: URL(string: "https://\(host)")!, apiKey: apiKey, session: URLSession(configuration: config))
        return (host, client)
    }

    static func requests(_ host: String) -> [SeenRequest] { lock.withLock { log[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let seen = SeenRequest(
            url: request.url!, method: request.httpMethod ?? "GET", headers: request.allHTTPHeaderFields ?? [:],
            body: Self.body(of: request))
        let host = request.url?.host ?? ""
        let handler = Self.lock.withLock { () -> Handler? in
            Self.log[host, default: []].append(seen)
            return Self.handlers[host]
        }
        let reply = handler?(seen) ?? UploadReply(status: 500, body: "{}")
        if let code = reply.failure {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        let http = HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

/// The text fields and the file part of a multipart upload body.
private struct UploadForm {
    var fields: [String: String] = [:]
    var fieldOrder: [String] = []
    var fileHeader: String?
    var file: Data?

    init(_ request: SeenRequest) throws {
        let type = try #require(request.header("Content-Type"))
        let prefix = "multipart/form-data; boundary="
        try #require(type.hasPrefix(prefix))
        let crlf = Data("\r\n".utf8)
        let delimiter = Data("--\(type.dropFirst(prefix.count))".utf8)
        let body = request.body
        var start = delimiter.count + crlf.count
        while let next = body.range(of: crlf + delimiter, in: start..<body.endIndex) {
            let part = body[start..<next.lowerBound]
            let split = try #require(part.range(of: crlf + crlf))
            let headers = String(decoding: part[part.startIndex..<split.lowerBound], as: UTF8.self)
            let content = Data(part[split.upperBound...])
            let disposition = try #require(headers.components(separatedBy: "\r\n").first)
            let afterName = try #require(disposition.range(of: "; name=\""))
            let name = String(disposition[afterName.upperBound...].prefix { $0 != "\"" })
            fieldOrder.append(name)
            if disposition.contains("; filename=") {
                fileHeader = headers
                file = content
            } else {
                fields[name] = String(decoding: content, as: UTF8.self)
            }
            start = next.upperBound + crlf.count
        }
    }
}

/// A fake Immich library: an upload of bytes it already has gets `duplicate` and the existing id.
private final class FakeLibrary: @unchecked Sendable {
    private let lock = NSLock()
    private var assets: [Data: String] = [:]
    /// Store the next upload, then drop the connection before the answer.
    private var dropNextAnswer = false

    var count: Int { lock.withLock { assets.count } }

    func dropAnswerOnce() { lock.withLock { dropNextAnswer = true } }

    func handle(_ request: SeenRequest) -> UploadReply {
        guard let form = try? UploadForm(request), let file = form.file else {
            return UploadReply(status: 400, body: "{}")
        }
        return lock.withLock {
            if let id = assets[file] { return .duplicate(id) }
            let id = UUID().uuidString.lowercased()
            assets[file] = id
            if dropNextAnswer {
                dropNextAnswer = false
                return UploadReply(status: 0, body: "", failure: .networkConnectionLost)
            }
            return .created(id)
        }
    }
}

/// An export-like media file: a UUID name in a scratch folder.
private struct ExportFile {
    let folder: URL
    let url: URL

    init(ext: String = "MOV", bytes: Data = Data("a video".utf8)) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("oj-uploader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent("\(UUID().uuidString).\(ext)")
        try bytes.write(to: url)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

private let createdAt = ISO8601DateFormatter().date(from: "2026-03-02T22:10:00Z")!

// MARK: Tests

@Suite struct ImmichUploaderTests {
    @Test func uploaderReturnsIdForCreatedAndDuplicate() async throws {
        let file = try ExportFile()
        defer { file.remove() }
        let created = "0f0e0d0c-0b0a-4908-8706-050403020100"
        let existing = "1a2b3c4d-5e6f-4071-8293-a4b5c6d7e8f9"
        let (host, client) = UploadStub.client { _ in .created(created) }
        let uploader = ImmichMediaUploader(client: client)
        #expect(try await uploader.upload(file: file.url, createdAt: createdAt) == created)

        let (otherHost, otherClient) = UploadStub.client { _ in .duplicate(existing) }
        #expect(
            try await ImmichMediaUploader(client: otherClient).upload(file: file.url, createdAt: createdAt) == existing)
        #expect(UploadStub.requests(host).count == 1)
        #expect(UploadStub.requests(otherHost).count == 1)
    }

    @Test func uploaderSendsExportFileName() async throws {
        let bytes = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let file = try ExportFile(ext: "heic", bytes: bytes)
        defer { file.remove() }
        let (host, client) = UploadStub.client(apiKey: "the-upload-key") { _ in
            .created("0f0e0d0c-0b0a-4908-8706-050403020100")
        }
        _ = try await ImmichMediaUploader(client: client).upload(file: file.url, createdAt: createdAt)

        let request = try #require(UploadStub.requests(host).first)
        #expect(request.method == "POST")
        #expect(request.url.path == "/api/assets")
        #expect(request.header("x-api-key") == "the-upload-key")
        let form = try UploadForm(request)
        let name = file.url.lastPathComponent
        #expect(form.fieldOrder == ["fileCreatedAt", "fileModifiedAt", "filename", "assetData"])
        #expect(
            form.fields == [
                "fileCreatedAt": "2026-03-02T22:10:00.000Z", "fileModifiedAt": "2026-03-02T22:10:00.000Z",
                "filename": name,
            ])
        #expect(
            form.fileHeader?.hasPrefix(#"Content-Disposition: form-data; name="assetData"; filename="\#(name)""#)
                == true)
        #expect(form.file == bytes)
    }

    @Test func uploaderPassesErrorsOn() async throws {
        let file = try ExportFile()
        defer { file.remove() }
        let (_, client) = UploadStub.client { _ in UploadReply(status: 403, body: "{}") }
        await #expect(throws: ImmichError.forbidden) {
            _ = try await ImmichMediaUploader(client: client).upload(file: file.url, createdAt: createdAt)
        }
    }

    /// Review focus 5: an upload whose answer is lost (Immich stored the file) and a rerun.
    /// Immich answers the second upload with `duplicate`: the entry links the existing asset, and
    /// Immich holds one copy. A third run uploads nothing.
    @Test func interruptedUploadLinksExistingAssetOnRerun() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let library = FakeLibrary()
        library.dropAnswerOnce()
        let (host, client) = UploadStub.client { library.handle($0) }
        let uploader = ImmichMediaUploader(client: client)
        let e2 = ImportFixtures.entry2
        let p4 = AssetRef(entryFile: e2, assetId: "P4").key

        await #expect(throws: URLError.self) { try await rig.commit(uploader: uploader) }
        #expect(UploadStub.requests(host).count == 1)
        #expect(library.count == 1)
        #expect(try rig.savedState()?.immichUploads[p4] == nil)
        #expect(try await rig.serverEntry(e2) == nil)

        let report = try await rig.commit(uploader: uploader)
        #expect(UploadStub.requests(host).count == 2)
        #expect(library.count == 1)
        let linked = try #require(try rig.savedState()?.immichUploads[p4])
        #expect(outcomes(report)[e2] == .created)
        #expect(immichIds(of: try await rig.serverEntry(e2)).contains(linked))
        let forms = try UploadStub.requests(host).map(UploadForm.init)
        #expect(forms.map { $0.fields["filename"] } == ["P4.jpeg", "P4.jpeg"])

        let rerun = try await rig.commit(uploader: uploader)
        #expect(UploadStub.requests(host).count == 2)
        #expect(outcomes(rerun)[e2] == .unchanged)
    }
}
