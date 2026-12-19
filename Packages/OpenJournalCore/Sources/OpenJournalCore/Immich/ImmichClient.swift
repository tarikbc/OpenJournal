import Foundation

public enum ImmichError: Error, Equatable, Sendable {
    case unauthorized
    case forbidden
    case http(Int)
    case invalidResponse
}

public enum ImmichMediaSize: String, Sendable {
    case thumbnail
    case preview
}

/// Immich's answer to an upload: the new asset (`isDuplicate == false`), or the asset Immich already has with the
/// same content (`isDuplicate == true`).
public struct ImmichUploadResult: Equatable, Sendable {
    public let id: String
    public let isDuplicate: Bool

    public init(id: String, isDuplicate: Bool) {
        self.id = id
        self.isDuplicate = isDuplicate
    }
}

/// Talks to Immich directly with the owner's API key.
public actor ImmichClient {
    private let apiBase: String
    private let apiKey: String
    private let session: URLSession

    /// `baseURL` is what the user types: an origin, maybe with a path prefix, a trailing `/`, or a trailing `/api`.
    public init(baseURL: URL, apiKey: String, session: URLSession = .shared) {
        var path = baseURL.path
        if path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/api") { path.removeLast(4) }
        var c = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        c.path = path + "/api"
        c.query = nil
        c.fragment = nil
        self.apiBase = c.string!
        self.apiKey = apiKey
        self.session = session
    }

    // MARK: Search

    private struct SearchBody: Encodable {
        struct TakenAt: Encodable { let gte: String; let lt: String }
        struct In<T: Encodable>: Encodable { let `in`: [T] }
        struct Filter: Encodable {
            var takenAt: TakenAt?
            var type = In(in: ["IMAGE", "VIDEO"])
            var visibility = In(in: ["timeline", "archive"])
            var checksum: In<String>?
        }
        struct OrderBy: Encodable { let field: String; let direction: String }
        var size: Int
        var withExif = true
        var cursor: String?
        var filter: Filter
        var orderBy: OrderBy?
    }

    /// Wire shape of a search page. Items of a type journals cannot use (audio, other) become nil.
    private struct SearchPage: Decodable {
        struct Assets: Decodable {
            let items: [Item]
            let nextCursor: String?
        }
        struct Item: Decodable {
            let asset: ImmichAsset?
            private enum K: String, CodingKey { case type }
            init(from decoder: Decoder) throws {
                let type = try decoder.container(keyedBy: K.self).decode(String.self, forKey: .type)
                asset = ImmichAssetType(rawValue: type) == nil ? nil : try ImmichAsset(from: decoder)
            }
        }
        let assets: Assets
    }

    /// Runs one search and follows `nextCursor` until it is null.
    private func searchAll(_ body: SearchBody) async throws -> [ImmichAsset] {
        var body = body
        var result: [ImmichAsset] = []
        while true {
            let data = try await send(try request("search/metadata", method: "POST", body: body))
            let page = try JSONDecoder().decode(SearchPage.self, from: data)
            result += page.assets.items.compactMap(\.asset)
            guard let next = page.assets.nextCursor else { return result }
            // A repeated cursor or an empty page with a cursor would loop forever.
            guard next != body.cursor, !page.assets.items.isEmpty else { throw ImmichError.invalidResponse }
            body.cursor = next
        }
    }

    public func assets(on window: DayWindow) async throws -> [ImmichAsset] {
        let range = window.utcQueryRange
        var filter = SearchBody.Filter()
        filter.takenAt = .init(gte: ImmichDates.format(range.gte), lt: ImmichDates.format(range.lt))
        let body = SearchBody(
            size: 250, filter: filter, orderBy: .init(field: "localDateTime", direction: "asc"))
        return try await searchAll(body)
            .filter { !$0.isTrashed && window.contains(localDateTime: $0.localDateTime) }
            .sorted { $0.localDateTime < $1.localDateTime }
    }

    /// Input and keys are base64 SHA-1.
    public func assets(withChecksums checksums: [String]) async throws -> [String: ImmichAsset] {
        let wanted = Set(checksums)
        var found: [String: ImmichAsset] = [:]
        var index = 0
        while index < checksums.count {
            let batch = Array(checksums[index..<min(index + 100, checksums.count)])
            index += 100
            var filter = SearchBody.Filter()
            filter.checksum = .init(in: batch)
            for asset in try await searchAll(SearchBody(size: 1000, filter: filter))
            where !asset.isTrashed && wanted.contains(asset.checksum) {
                found[asset.checksum] = asset
            }
        }
        return found
    }

    // MARK: Single asset, media, version

    /// Nil when Immich says 404, or 400 for a malformed id.
    public func asset(id: String) async throws -> ImmichAsset? {
        do {
            let data = try await send(try request("assets/\(id)"))
            return try JSONDecoder().decode(ImmichAsset.self, from: data)
        } catch ImmichError.http(let code) where code == 404 || code == 400 {
            return nil
        }
    }

    /// Carries the API key: load it with `RedirectGuard.sameOrigin` as the task delegate.
    public nonisolated func thumbnailRequest(id: String, size: ImmichMediaSize) -> URLRequest {
        var r = URLRequest(url: url("assets/\(id)/thumbnail", query: [URLQueryItem(name: "size", value: size.rawValue)]))
        r.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        return r
    }

    /// Carries the API key: load it only through a loader that refuses redirects to another origin
    /// (`RedirectGuard.sameOrigin`).
    public nonisolated func playbackRequest(id: String) -> URLRequest {
        var r = URLRequest(url: url("assets/\(id)/video/playback"))
        r.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        return r
    }

    public func serverVersion() async throws -> String {
        struct Version: Decodable { let major: Int; let minor: Int; let patch: Int }
        let data = try await send(try request("server/version"))
        let v = try JSONDecoder().decode(Version.self, from: data)
        return "\(v.major).\(v.minor).\(v.patch)"
    }

    /// True when Immich answers `GET /api/server/ping` with `{"res":"pong"}`. Sends no API key (the endpoint is
    /// public). Any failure is false.
    public func ping() async -> Bool {
        struct Pong: Decodable { let res: String }
        var r = URLRequest(url: url("server/ping"))
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let data = try? await send(r, redirects: .noRedirects) else { return false }
        return (try? JSONDecoder().decode(Pong.self, from: data))?.res == "pong"
    }

    // MARK: Upload

    /// The name prefix of the temporary body files of `uploadAsset`.
    static let uploadBodyPrefix = "immich-upload-"

    /// Removes the body files that `uploadAsset` left in `folder` (the temp folder) when its process was killed
    /// during an upload: regular files of this user named `immich-upload-<UUID>`, last changed more than `age`
    /// seconds before `now` (so an upload that runs now is never touched). Returns how many it removed. Errors are
    /// ignored: a file that cannot be removed stays.
    @discardableResult
    public nonisolated static func removeStaleUploadBodies(
        in folder: URL = FileManager.default.temporaryDirectory, olderThan age: TimeInterval = 3600, now: Date = Date()
    ) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return 0 }
        let cutoff = now.timeIntervalSince1970 - age
        var removed = 0
        for name in names where name.hasPrefix(uploadBodyPrefix) {
            guard UUID(uuidString: String(name.dropFirst(uploadBodyPrefix.count))) != nil else { continue }
            let path = folder.appendingPathComponent(name).path
            var info = stat()
            // lstat: a link is never followed, and never removed.
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                Double(info.st_mtimespec.tv_sec) < cutoff
            else { continue }
            if unlink(path) == 0 { removed += 1 }
        }
        return removed
    }

    /// Uploads `file` as a new asset: `POST /api/assets` (Immich 3.x and 4.x, the key needs `asset.upload`). The
    /// `multipart/form-data` body has, in this order, `fileCreatedAt` and `fileModifiedAt` (both `createdAt`),
    /// `filename`, then `assetData` (the file). Its fields name no device and no app (Immich 3.x and 4.x have no
    /// device fields); the User-Agent is the session's (URLSession's default names the process).
    ///
    /// Immich answers a file it already has (the same SHA-1 for this user) with that asset's id and
    /// `isDuplicate`. Note that this asset can be in Immich's trash.
    ///
    /// The body is written to a new temporary file (mode 600) that is removed on every exit, and it is sent from
    /// that file, so a large video never sits in memory. It needs free space for one more copy of the file. A file
    /// that cannot be read throws a `POSIXError` (no path in it) before any request.
    public func uploadAsset(file: URL, filename: String, createdAt: Date) async throws -> ImmichUploadResult {
        let source = try UploadFiles.openForReading(file)
        let multipart = MultipartBody()
        let body = FileManager.default.temporaryDirectory.appendingPathComponent(
            Self.uploadBodyPrefix + UUID().uuidString)
        let out = try UploadFiles.createPrivate(body)
        defer { try? FileManager.default.removeItem(at: body) }
        let date = ImmichDates.format(createdAt)
        try multipart.write(
            fields: [("fileCreatedAt", date), ("fileModifiedAt", date), ("filename", filename)],
            file: (name: "assetData", filename: filename, contents: source), to: out)
        try out.close()
        try source.close()

        var r = URLRequest(url: url("assets"))
        r.httpMethod = "POST"
        r.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.setValue(multipart.contentType, forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: r, fromFile: body, delegate: RedirectGuard.sameOrigin)
        let payload = try Self.checked(data, response)

        struct Answer: Decodable {
            let id: String
            let status: String
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: payload), UUID(uuidString: answer.id) != nil
        else { throw ImmichError.invalidResponse }
        switch answer.status {
        case "created": return ImmichUploadResult(id: answer.id, isDuplicate: false)
        case "duplicate": return ImmichUploadResult(id: answer.id, isDuplicate: true)
        default: throw ImmichError.invalidResponse
        }
    }

    // MARK: Plumbing

    private nonisolated func url(_ endpoint: String, query: [URLQueryItem] = []) -> URL {
        var c = URLComponents(string: apiBase + "/" + endpoint)!
        if !query.isEmpty { c.queryItems = query }
        return c.url!
    }

    private func request(_ endpoint: String, method: String = "GET", body: (any Encodable)? = nil) throws -> URLRequest {
        var r = URLRequest(url: url(endpoint))
        r.httpMethod = method
        r.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONEncoder().encode(body)
        }
        return r
    }

    /// Every request goes through `RedirectGuard`: a redirect never takes the API key to another origin.
    private func send(_ request: URLRequest, redirects: RedirectGuard = .sameOrigin) async throws -> Data {
        let (data, response) = try await session.data(for: request, delegate: redirects)
        return try Self.checked(data, response)
    }

    /// The body of a 2xx answer. A redirect that `RedirectGuard` refused ends here as `.http(3xx)`.
    private static func checked(_ data: Data, _ response: URLResponse) throws -> Data {
        guard let http = response as? HTTPURLResponse else { throw ImmichError.invalidResponse }
        switch http.statusCode {
        case 200..<300: return data
        case 401: throw ImmichError.unauthorized
        case 403: throw ImmichError.forbidden
        default: throw ImmichError.http(http.statusCode)
        }
    }
}

// MARK: - Upload body

/// A `multipart/form-data` body with a random boundary.
private struct MultipartBody {
    /// The file is copied in pieces of this size.
    static let copyChunk = 1 << 20

    let boundary = "Boundary-" + UUID().uuidString

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    /// Writes the text fields, then the file part (`application/octet-stream`), then the closing boundary.
    func write(
        fields: [(name: String, value: String)], file: (name: String, filename: String, contents: FileHandle),
        to out: FileHandle
    ) throws {
        for field in fields {
            let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(Self.quoted(field.name))\"\r\n\r\n"
            try out.write(contentsOf: Data((header + field.value + "\r\n").utf8))
        }
        let header =
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(Self.quoted(file.name))\"; "
            + "filename=\"\(Self.quoted(file.filename))\"\r\nContent-Type: application/octet-stream\r\n\r\n"
        try out.write(contentsOf: Data(header.utf8))
        while let chunk = try file.contents.read(upToCount: Self.copyChunk), !chunk.isEmpty {
            try out.write(contentsOf: chunk)
        }
        try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    /// A value for a quoted header parameter, as browsers encode form data: `"`, CR and LF become `%22`, `%0D` and
    /// `%0A`, so a name cannot end the parameter or the header line.
    static func quoted(_ s: String) -> String {
        var result = ""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": result += "%22"
            case "\r": result += "%0D"
            case "\n": result += "%0A"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

/// File access for uploads. Errors are `POSIXError`s, which hold no path.
private enum UploadFiles {
    /// Opens a regular file for reading. The open does not block (`O_NONBLOCK`), so a FIFO or a
    /// device at the path is refused by the regular-file check instead of waiting for a writer;
    /// the flag is cleared once the file is known to be regular.
    static func openForReading(_ url: URL) throws -> FileHandle {
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        }
        guard fd >= 0 else { throw lastError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw lastError() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0 else { throw lastError() }
        return handle
    }

    /// Creates a new file with mode 600 (never an existing file or a link).
    static func createPrivate(_ url: URL) throws -> FileHandle {
        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else {
                errno = EINVAL
                return -1
            }
            return open(path, flags, 0o600)
        }
        guard fd >= 0 else { throw lastError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fchmod(fd, 0o600) == 0 else {
            let error = lastError()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return handle
    }

    private static func lastError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
