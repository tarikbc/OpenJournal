import Foundation
import JournalImport
import OpenJournalCore
import Testing

// MARK: A local Immich stub

/// A canned answer of the upload stub.
struct UploadReply: Sendable {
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
struct SeenRequest: Sendable {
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
final class UploadStub: URLProtocol, @unchecked Sendable {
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
struct UploadForm {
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

/// A fake Immich library. An upload of bytes it already has (also in its trash) gets `duplicate`
/// and the existing id, as Immich 3.4.3 answers. `GET /api/assets/{id}` answers the asset with
/// its `isTrashed`, or 404. Any other request is answered 500: the tests check that there is none.
final class FakeLibrary: @unchecked Sendable {
    private struct Asset {
        let bytes: Data
        var trashed: Bool
        /// In the Locked Folder: a lookup with an API key answers 400, as Immich does for an asset
        /// the key may not read; an upload of the same bytes still answers `duplicate` with its id.
        var locked = false
    }

    private let lock = NSLock()
    private var assets: [String: Asset] = [:]
    /// Store the next upload, then drop the connection before the answer.
    private var dropNextAnswer = false

    var count: Int { lock.withLock { assets.count } }

    func dropAnswerOnce() { lock.withLock { dropNextAnswer = true } }

    /// Adds an asset with `bytes` (as the user's own upload from before) and returns its id.
    func add(_ bytes: Data, trashed: Bool = false) -> String {
        let id = UUID().uuidString.lowercased()
        lock.withLock { assets[id] = Asset(bytes: bytes, trashed: trashed) }
        return id
    }

    func isTrashed(_ id: String) -> Bool? { lock.withLock { assets[id]?.trashed } }

    /// The user restores the asset from the trash in Immich.
    func restore(_ id: String) { lock.withLock { assets[id]?.trashed = false } }

    /// The user empties the trash: the asset is gone.
    func purge(_ id: String) { lock.withLock { _ = assets.removeValue(forKey: id) } }

    /// The user moves the asset into (true) or out of (false) the Locked Folder.
    func setLocked(_ id: String, _ locked: Bool) { lock.withLock { assets[id]?.locked = locked } }

    func handle(_ request: SeenRequest) -> UploadReply {
        let path = request.url.path
        if request.method == "POST", path == "/api/assets" { return upload(request) }
        if request.method == "GET", path.hasPrefix("/api/assets/") {
            let id = String(path.dropFirst("/api/assets/".count))
            guard let asset = lock.withLock({ assets[id] }) else {
                return UploadReply(status: 404, body: #"{"message":"Not found"}"#)
            }
            if asset.locked {
                return UploadReply(status: 400, body: #"{"message":"Not found or no asset.read access"}"#)
            }
            return UploadReply(
                status: 200,
                body: #"{"id":"\#(id)","type":"IMAGE","localDateTime":"2026-03-02T22:10:00.000Z","#
                    + #""fileCreatedAt":"2026-03-02T22:10:00.000Z","checksum":"c","isTrashed":\#(asset.trashed)}"#)
        }
        return UploadReply(status: 500, body: "{}")
    }

    private func upload(_ request: SeenRequest) -> UploadReply {
        guard let form = try? UploadForm(request), let file = form.file else {
            return UploadReply(status: 400, body: "{}")
        }
        return lock.withLock {
            if let id = assets.first(where: { $0.value.bytes == file })?.key { return .duplicate(id) }
            let id = UUID().uuidString.lowercased()
            assets[id] = Asset(bytes: file, trashed: false)
            if dropNextAnswer {
                dropNextAnswer = false
                return UploadReply(status: 0, body: "", failure: .networkConnectionLost)
            }
            return .created(id)
        }
    }
}

/// The requests the stub host saw, as `METHOD path` lines.
func requestLines(_ host: String) -> [String] {
    UploadStub.requests(host).map { "\($0.method) \($0.url.path)" }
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

private let e1 = ImportFixtures.entry1
private let e2 = ImportFixtures.entry2
private let e3 = ImportFixtures.entry3
private let p4 = AssetRef(entryFile: ImportFixtures.entry2, assetId: "P4").key

/// The bytes of the fixture's P4 photo (the one `.upload` asset of the plan).
private func p4Bytes(_ rig: ImportRig) throws -> Data {
    try Data(contentsOf: rig.builder.exportRoot.appendingPathComponent("Resources/P4.jpeg"))
}

@Suite struct ImmichUploaderTests {
    @Test func uploaderReturnsIdForCreatedAndDuplicate() async throws {
        let file = try ExportFile()
        defer { file.remove() }
        let created = "0f0e0d0c-0b0a-4908-8706-050403020100"
        let (host, client) = UploadStub.client { _ in .created(created) }
        #expect(
            try await ImmichMediaUploader(client: client).upload(file: file.url, createdAt: createdAt)
                == .asset(created))
        #expect(requestLines(host) == ["POST /api/assets"])  // a new asset is not looked up

        let library = FakeLibrary()
        let existing = library.add(try Data(contentsOf: file.url))
        let (otherHost, otherClient) = UploadStub.client { library.handle($0) }
        #expect(
            try await ImmichMediaUploader(client: otherClient).upload(file: file.url, createdAt: createdAt)
                == .asset(existing))
        #expect(requestLines(otherHost) == ["POST /api/assets", "GET /api/assets/\(existing)"])
        #expect(library.count == 1)
    }

    /// A duplicate in the trash, or one Immich does not find, is not linked.
    @Test func uploaderChecksDuplicateIsLive() async throws {
        let file = try ExportFile()
        defer { file.remove() }
        let library = FakeLibrary()
        let trashed = library.add(try Data(contentsOf: file.url), trashed: true)
        let (host, client) = UploadStub.client { library.handle($0) }
        let uploader = ImmichMediaUploader(client: client)
        #expect(try await uploader.upload(file: file.url, createdAt: createdAt) == .inTrash(trashed))
        #expect(try await uploader.assetState(id: trashed) == .inTrash)
        library.restore(trashed)
        #expect(try await uploader.assetState(id: trashed) == .live)
        library.purge(trashed)
        #expect(try await uploader.assetState(id: trashed) == .gone)
        #expect(library.isTrashed(trashed) == nil)
        #expect(
            requestLines(host) == [
                "POST /api/assets", "GET /api/assets/\(trashed)", "GET /api/assets/\(trashed)",
                "GET /api/assets/\(trashed)", "GET /api/assets/\(trashed)",
            ])

        // Immich answers a duplicate it then does not find.
        let gone = "1a2b3c4d-5e6f-4071-8293-a4b5c6d7e8f9"
        let (_, goneClient) = UploadStub.client { request in
            request.method == "POST" ? .duplicate(gone) : UploadReply(status: 404, body: "{}")
        }
        #expect(
            try await ImmichMediaUploader(client: goneClient).upload(file: file.url, createdAt: createdAt)
                == .inTrash(gone))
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
        // A key without asset.read cannot check a duplicate: the run stops.
        let library = FakeLibrary()
        _ = library.add(try Data(contentsOf: file.url))
        let (_, readClient) = UploadStub.client { request in
            request.method == "GET" ? UploadReply(status: 403, body: "{}") : library.handle(request)
        }
        await #expect(throws: ImmichError.forbidden) {
            _ = try await ImmichMediaUploader(client: readClient).upload(file: file.url, createdAt: createdAt)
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

        await #expect(throws: URLError.self) { try await rig.commit(uploader: uploader) }
        #expect(requestLines(host) == ["POST /api/assets"])
        #expect(library.count == 1)
        #expect(try rig.savedState()?.immichUploads[p4] == nil)
        #expect(try await rig.serverEntry(e2) == nil)

        let report = try await rig.commit(uploader: uploader)
        let linked = try #require(try rig.savedState()?.immichUploads[p4])
        #expect(requestLines(host) == ["POST /api/assets", "POST /api/assets", "GET /api/assets/\(linked)"])
        #expect(library.count == 1)
        #expect(outcomes(report)[e2] == .created)
        #expect(immichIds(of: try await rig.serverEntry(e2)) == ["im-p2b", linked])
        let forms = try UploadStub.requests(host).filter { $0.method == "POST" }.map(UploadForm.init)
        #expect(forms.map { $0.fields["filename"] } == ["P4.jpeg", "P4.jpeg"])

        let rerun = try await rig.commit(uploader: uploader)
        #expect(UploadStub.requests(host).count == 3)
        #expect(outcomes(rerun)[e2] == .unchanged)
    }

    /// Ruling on a duplicate in the Immich trash: not linked, not restored, reported; the entry is
    /// stored without it, and the state keeps the id so a rerun looks it up instead of uploading.
    @Test func duplicateOfTrashedAssetIsReported() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let library = FakeLibrary()
        let trashed = library.add(try p4Bytes(rig), trashed: true)
        let (host, client) = UploadStub.client { library.handle($0) }

        let report = try await rig.commit(uploader: ImmichMediaUploader(client: client))

        #expect(outcomes(report) == [e1: .created, e2: .created, e3: .created])
        #expect(immichIds(of: try await rig.serverEntry(e2)) == ["im-p2b"])
        #expect(
            report.items.contains(ReportItem(entryFile: e2, assetId: "P4", kind: "photo", reason: .duplicateInTrash)))
        #expect(!report.items.contains { $0.assetId == "P4" && $0.reason != .duplicateInTrash })
        #expect(report.count(.duplicateInTrash) == 1)
        #expect(report.count(.notInImmich) == 0)
        #expect(report.count(.uploaded) == 0)
        let state = try #require(try rig.savedState())
        #expect(state.immichUploads.isEmpty)
        #expect(state.trashedDuplicates == [p4: trashed])
        // One upload and one read: no restore and no other write.
        #expect(requestLines(host) == ["POST /api/assets", "GET /api/assets/\(trashed)"])
        #expect(library.isTrashed(trashed) == true)
        #expect(library.count == 1)
        #expect(
            report.summary.contains(
                "  duplicateInTrash: 1 (in the Immich trash or Locked Folder: restore them, or move them out, "
                    + "then run the import again with --upload-unmatched)"))
    }

    @Test func rerunAfterRestoreLinksIt() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let library = FakeLibrary()
        let trashed = library.add(try p4Bytes(rig), trashed: true)
        let (host, client) = UploadStub.client { library.handle($0) }
        let uploader = ImmichMediaUploader(client: client)
        _ = try await rig.commit(uploader: uploader)

        // Still in the trash: a lookup, no upload, nothing sent.
        let still = try await rig.commit(uploader: uploader)
        #expect(outcomes(still) == [e1: .unchanged, e2: .unchanged, e3: .unchanged])
        #expect(still.count(.duplicateInTrash) == 1)
        #expect(requestLines(host).dropFirst(2) == ["GET /api/assets/\(trashed)"])
        #expect(await rig.server.entries[rig.id(e2)]?.revision == 1)

        // The user restores it in Immich: the rerun links it (an update), with no upload.
        library.restore(trashed)
        let restored = try await rig.commit(uploader: uploader)
        #expect(outcomes(restored) == [e1: .unchanged, e2: .updated, e3: .unchanged])
        #expect(immichIds(of: try await rig.serverEntry(e2)) == ["im-p2b", trashed])
        #expect(await rig.server.entries[rig.id(e2)]?.revision == 2)
        #expect(restored.items.contains(ReportItem(entryFile: e2, assetId: "P4", kind: "photo", reason: .uploaded)))
        #expect(restored.count(.duplicateInTrash) == 0)
        let state = try #require(try rig.savedState())
        #expect(state.immichUploads == [p4: trashed])
        #expect(state.trashedDuplicates.isEmpty)
        #expect(requestLines(host).dropFirst(3) == ["GET /api/assets/\(trashed)"])

        // Linked now: no more Immich calls.
        let after = try await rig.commit(uploader: uploader)
        #expect(outcomes(after)[e2] == .unchanged)
        #expect(UploadStub.requests(host).count == 4)
        #expect(requestLines(host).allSatisfy { $0 == "POST /api/assets" || $0.hasPrefix("GET /api/assets/") })
        #expect(library.count == 1)
    }

    /// Ruling: a recorded duplicate that Immich no longer has (purged from the trash) is uploaded
    /// again. Immich takes it as new, or answers a duplicate for another live copy (linked as
    /// usual). Either way the record leaves `trashedDuplicates`.
    @Test func purgedTrashDuplicateIsUploadedAgain() async throws {
        for anotherLiveCopy in [false, true] {
            let rig = try await ImportRig.make()
            defer { rig.f.remove() }
            let library = FakeLibrary()
            let bytes = try p4Bytes(rig)
            let trashed = library.add(bytes, trashed: true)
            let (host, client) = UploadStub.client { library.handle($0) }
            let uploader = ImmichMediaUploader(client: client)
            _ = try await rig.commit(uploader: uploader)
            #expect(try rig.savedState()?.trashedDuplicates == [p4: trashed])
            library.purge(trashed)
            // The user uploaded the photo again from the phone: Immich has a live copy.
            let copy = anotherLiveCopy ? library.add(bytes) : nil

            let report = try await rig.commit(uploader: uploader)

            let state = try #require(try rig.savedState())
            let linked = try #require(state.immichUploads[p4], "\(anotherLiveCopy)")
            #expect(state.trashedDuplicates.isEmpty)
            #expect(linked != trashed)
            if let copy { #expect(linked == copy) }
            #expect(outcomes(report) == [e1: .unchanged, e2: .updated, e3: .unchanged], "\(anotherLiveCopy)")
            #expect(immichIds(of: try await rig.serverEntry(e2)) == ["im-p2b", linked])
            #expect(report.count(.duplicateInTrash) == 0)
            #expect(report.items.contains(ReportItem(entryFile: e2, assetId: "P4", kind: "photo", reason: .uploaded)))
            #expect(library.count == 1)
            // Run 1: upload + lookup. Run 2: lookup (404), upload again, and a lookup of a duplicate.
            let expected =
                ["POST /api/assets", "GET /api/assets/\(trashed)", "GET /api/assets/\(trashed)", "POST /api/assets"]
                + (anotherLiveCopy ? ["GET /api/assets/\(linked)"] : [])
            #expect(requestLines(host) == expected, "\(anotherLiveCopy)")

            // Resolved: the next run makes no Immich call.
            let after = try await rig.commit(uploader: uploader)
            #expect(outcomes(after)[e2] == .unchanged)
            #expect(requestLines(host) == expected)
        }
    }

    /// Ruling: a duplicate the key cannot read (Immich's Locked Folder: a lookup answers 400, an
    /// upload answers `duplicate` with the same id) is uploaded again once, which tells it from a
    /// purged one, then kept as hidden and never uploaded again. Moved out of the Locked Folder, it
    /// is linked.
    @Test func lockedFolderDuplicateIsNotUploadedOnEveryRun() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let library = FakeLibrary()
        let locked = library.add(try p4Bytes(rig))
        library.setLocked(locked, true)
        let (host, client) = UploadStub.client { library.handle($0) }
        let uploader = ImmichMediaUploader(client: client)
        let get = "GET /api/assets/\(locked)"

        // Run 1: the upload gets a duplicate that the lookup does not find: recorded as in the trash.
        let first = try await rig.commit(uploader: uploader)
        #expect(requestLines(host) == ["POST /api/assets", get])
        #expect(try rig.savedState()?.trashedDuplicates == [p4: locked])
        #expect(first.count(.duplicateInTrash) == 1)

        // Run 2: still not found, so the file is uploaded again; the same id again → hidden.
        let second = try await rig.commit(uploader: uploader)
        #expect(requestLines(host) == ["POST /api/assets", get, get, "POST /api/assets", get])
        let state = try #require(try rig.savedState())
        #expect(state.hiddenDuplicates == [p4: locked])
        #expect(state.trashedDuplicates.isEmpty)
        #expect(state.immichUploads.isEmpty)
        #expect(outcomes(second) == [e1: .unchanged, e2: .unchanged, e3: .unchanged])
        #expect(second.count(.duplicateInTrash) == 1)
        #expect(second.count(.notInImmich) == 0)

        // Runs 3 and 4: a lookup only, never another upload.
        for _ in 0..<2 {
            let rerun = try await rig.commit(uploader: uploader)
            #expect(outcomes(rerun)[e2] == .unchanged)
            #expect(rerun.count(.duplicateInTrash) == 1)
        }
        #expect(requestLines(host).filter { $0 == "POST /api/assets" }.count == 2)
        #expect(requestLines(host).suffix(2) == [get, get])
        // The dry run counts it as not linked, with no stand-in upload.
        let hiddenState = try #require(try rig.savedState())
        let dry = try DryRunner.run(rig.plan, builder: rig.builder, state: hiddenState, uploadUnmatched: true)
        #expect(dry.count(.duplicateInTrash) == 1)
        #expect(dry.count(.uploaded) == 0)

        // The user moves it out of the Locked Folder: the rerun links it, with no upload.
        library.setLocked(locked, false)
        let unlocked = try await rig.commit(uploader: uploader)
        #expect(outcomes(unlocked)[e2] == .updated)
        #expect(immichIds(of: try await rig.serverEntry(e2)) == ["im-p2b", locked])
        let after = try #require(try rig.savedState())
        #expect(after.immichUploads == [p4: locked])
        #expect(after.hiddenDuplicates.isEmpty)
        #expect(requestLines(host).filter { $0 == "POST /api/assets" }.count == 2)
        #expect(library.count == 1)
    }

    /// Without an uploader (no Immich call) and in the dry run, the recorded duplicate in the trash
    /// is reported as such, and the dry run gives it no stand-in upload.
    @Test func trashedDuplicateIsReportedWithoutLookup() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let library = FakeLibrary()
        _ = library.add(try p4Bytes(rig), trashed: true)
        let (host, client) = UploadStub.client { library.handle($0) }
        _ = try await rig.commit(uploader: ImmichMediaUploader(client: client))
        let state = try #require(try rig.savedState())

        let plain = try await rig.commit()
        #expect(outcomes(plain)[e2] == .unchanged)
        #expect(plain.count(.duplicateInTrash) == 1)
        #expect(plain.count(.notInImmich) == 0)
        #expect(UploadStub.requests(host).count == 2)

        let fake = FakeUploader()
        for uploadUnmatched in [false, true] {
            let dry = try DryRunner.run(
                rig.plan, builder: rig.builder, state: state, uploadUnmatched: uploadUnmatched, uploader: fake)
            #expect(outcomes(dry)[e2] == .unchanged, "\(uploadUnmatched)")
            #expect(dry.count(.duplicateInTrash) == 1, "\(uploadUnmatched)")
            #expect(dry.count(.uploaded) == 0, "\(uploadUnmatched)")
        }
        #expect(await fake.calls.isEmpty)
        #expect(await fake.checks.isEmpty)
    }

    @Test func stateKeepsTrashedDuplicates() throws {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("oj-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: out) }
        let state = ImportState(
            server: "https://journal.test", feedId: "ff", immichUploads: ["a": "im-a"], trashedDuplicates: ["b": "im-b"]
        )
        try state.save(out: out)
        #expect(try ImportState.load(out: out) == state)
        #expect(String(describing: state) == "ImportState(entries: 0, uploads: 1, inTrash: 1, hidden: 0)")

        // A state file from before this field: no duplicates in the trash.
        let older = #"{"entries":{},"feedId":null,"immichUploads":{},"schema":1,"server":"https://journal.test"}"#
        try Data(older.utf8).write(to: ImportState.file(out: out))
        #expect(try ImportState.load(out: out)?.trashedDuplicates == [:])
        #expect(try ImportState.load(out: out)?.hiddenDuplicates == [:])

        let hidden = ImportState(server: "https://journal.test", hiddenDuplicates: ["c": "im-c"])
        try hidden.save(out: out)
        #expect(try ImportState.load(out: out) == hidden)
        #expect(String(describing: hidden) == "ImportState(entries: 0, uploads: 0, inTrash: 0, hidden: 1)")
    }
}
