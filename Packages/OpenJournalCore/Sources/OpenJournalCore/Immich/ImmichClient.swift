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
        guard let http = response as? HTTPURLResponse else { throw ImmichError.invalidResponse }
        switch http.statusCode {
        case 200..<300: return data
        case 401: throw ImmichError.unauthorized
        case 403: throw ImmichError.forbidden
        default: throw ImmichError.http(http.statusCode)
        }
    }
}
