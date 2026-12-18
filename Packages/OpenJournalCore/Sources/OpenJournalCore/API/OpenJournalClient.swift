import Foundation

/// Client for the OpenJournal server API (spec/FORMAT.md section 3).
public actor OpenJournalClient {
    private let baseURL: URL
    /// The path prefix of `baseURL` without a trailing `/` (empty for an origin), percent-encoded.
    private let basePath: String
    private let token: String?
    private let session: URLSession

    /// `baseURL` is an origin, maybe with a path prefix and a trailing `/` (for a server behind a proxy path).
    public init(baseURL: URL, token: String?, session: URLSession = .shared) {
        var path = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        while path.hasSuffix("/") { path.removeLast() }
        self.baseURL = baseURL
        self.basePath = path
        self.token = token
        self.session = session
    }

    // MARK: Public API

    /// Returns the server version.
    public func health() async throws -> String {
        struct Health: Decodable { let version: String }
        let (data, _) = try await send("GET", "/v1/health", auth: false)
        return try JSONDecoder().decode(Health.self, from: data).version
    }

    /// True when the server answers `GET /v1/health` with `"ok": true`. Sends no token. Any failure is false.
    public func isHealthy() async -> Bool {
        struct Health: Decodable { let ok: Bool }
        guard let (data, _) = try? await send("GET", "/v1/health", auth: false, redirects: .noRedirects) else {
            return false
        }
        return (try? JSONDecoder().decode(Health.self, from: data))?.ok == true
    }

    /// Asks the server to prove it knows this device's token (`POST /v1/proof`). Never sends the token, even when
    /// this client has one, and follows no redirect: only the address asked may answer. Returns the raw proof;
    /// `ProofProbe` checks it.
    public func proof(deviceId: String, nonce: String) async throws -> Data {
        struct Answer: Decodable { let proof: String }
        let body = try JSONEncoder().encode(["deviceId": deviceId, "nonce": nonce])
        let (data, _) = try await send(
            "POST", "/v1/proof", body: body, auth: false, redirects: .noRedirects, exactURL: true)
        guard let proof = Data(base64Encoded: try JSONDecoder().decode(Answer.self, from: data).proof) else {
            throw OpenJournalAPIError.invalidResponse
        }
        return proof
    }

    public func pair(code: String, deviceName: String) async throws -> PairResult {
        let body = try JSONEncoder().encode(["code": code, "deviceName": deviceName])
        let (data, _) = try await send("POST", "/v1/pair", body: body, auth: false)
        return try JSONDecoder().decode(PairResult.self, from: data)
    }

    /// Returns nil when the server has no keyring yet.
    public func keyring() async throws -> Keyring? {
        do {
            let (data, _) = try await send("GET", "/v1/keyring")
            return try JSONDecoder().decode(Keyring.self, from: data)
        } catch OpenJournalAPIError.notFound {
            return nil
        }
    }

    public func createKeyring(_ keyring: Keyring) async throws {
        _ = try await send("PUT", "/v1/keyring", body: try JSONEncoder().encode(keyring))
    }

    public func changes(since: Int64, limit: Int = 200) async throws -> ChangesPage {
        let (data, _) = try await send("GET", "/v1/changes", query: "since=\(since)&limit=\(limit)")
        return try JSONDecoder().decode(ChangesPage.self, from: data)
    }

    /// Follows `more` until the feed ends. Every version the server returns is kept, in `seq` order.
    /// Throws `feedChanged` if the feed id changes between pages (a restore during the sync).
    public func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String) {
        try await allChanges(since: since, beforeNextPage: {})
    }

    /// `allChanges(since:)` that calls `beforeNextPage` before each page after the first; an error it throws stops
    /// the pull.
    public func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        let feed = try await changePages(since: since, beforeNextPage: beforeNextPage)
        return (feed.pages.flatMap(\.changes), feed.pages.last?.cursor ?? since, feed.feedId)
    }

    /// `allChanges(since:beforeNextPage:)` page by page: every page the server sent, in order, with the same call
    /// of `beforeNextPage` before each page after the first. It fetches every page before it returns.
    public func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        var pages: [ChangesPage] = []
        var cursor = since
        while true {
            if !pages.isEmpty { try await beforeNextPage() }
            let page = try await changes(since: cursor)
            guard pages.first.map({ $0.feedId == page.feedId }) ?? true else { throw OpenJournalAPIError.feedChanged }
            pages.append(page)
            guard page.more else { return (pages, page.feedId) }
            // A page with more rows to come must move the cursor, or the loop would never end.
            guard page.cursor > cursor else { throw OpenJournalAPIError.invalidResponse }
            cursor = page.cursor
        }
    }

    /// Returns the new change sequence number and the feed id.
    /// Throws `tooLarge` without sending if `blob` is over `OpenJournalLimits.maxEntryBlobBytes`.
    public func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        guard blob.count <= OpenJournalLimits.maxEntryBlobBytes else { throw OpenJournalAPIError.tooLarge }
        struct Request: Encodable { let revision: UInt64; let blob: Data }
        let body = try JSONEncoder().encode(Request(revision: revision, blob: blob))
        let (data, _) = try await send("PUT", "/v1/entries/\(Self.wireID(id))", body: body)
        return try JSONDecoder().decode(PutResult.self, from: data)
    }

    /// Throws `tooLarge` without sending if `data` is over `OpenJournalLimits.maxAttachmentBytes`.
    public func putAttachment(id: UUID, data: Data) async throws {
        guard data.count <= OpenJournalLimits.maxAttachmentBytes else { throw OpenJournalAPIError.tooLarge }
        _ = try await send(
            "PUT", "/v1/attachments/\(Self.wireID(id))", body: data, contentType: "application/octet-stream")
    }

    public func attachment(id: UUID) async throws -> Data {
        try await send("GET", "/v1/attachments/\(Self.wireID(id))").0
    }

    // MARK: Transport

    private static func wireID(_ id: UUID) -> String { id.uuidString.lowercased() }

    /// Every request goes through `RedirectGuard`: a redirect never takes the token to another origin. `exactURL`
    /// also refuses an answer from any origin or path but the one asked.
    private func send(
        _ method: String, _ path: String, query: String? = nil, body: Data? = nil,
        contentType: String = "application/json", auth: Bool = true, redirects: RedirectGuard = .sameOrigin,
        exactURL: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw OpenJournalAPIError.badRequest
        }
        components.percentEncodedPath = basePath + path
        components.query = query
        components.fragment = nil
        guard let url = components.url else { throw OpenJournalAPIError.badRequest }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if auth, let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request, delegate: redirects)
        guard let http = response as? HTTPURLResponse else { throw OpenJournalAPIError.invalidResponse }
        if exactURL, !Self.isSameEndpoint(http.url, url) { throw OpenJournalAPIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw Self.error(status: http.statusCode, body: data) }
        return (data, http)
    }

    /// The answer came from the URL that was asked: same origin and path. The network may report the host in
    /// lowercase, so the URLs are not compared as text.
    private static func isSameEndpoint(_ answered: URL?, _ asked: URL) -> Bool {
        guard let answered, RedirectGuard.isSameOrigin(answered, asked) else { return false }
        return answered.path(percentEncoded: true) == asked.path(percentEncoded: true)
    }

    private static func error(status: Int, body: Data) -> OpenJournalAPIError {
        struct Body: Decodable { let error: String; let currentRevision: UInt64? }
        // Text/plain 404 and 405 from the router are not JSON, so they fall through to `.http`.
        let code = (try? JSONDecoder().decode(Body.self, from: body))
        switch (status, code?.error) {
        case (400, _): return .badRequest
        case (401, _): return .unauthorized
        case (403, "invalid_invite"): return .invalidInvite
        case (404, "not_found"): return .notFound
        case (409, "exists"): return .exists
        case (409, "conflict"):
            guard let current = code?.currentRevision else { return .http(status) }
            return .conflict(currentRevision: current)
        case (413, _): return .tooLarge
        case (429, _): return .pairingLocked
        default: return .http(status)
        }
    }
}
