import Foundation

/// Reachability probes: a quick request to a public endpoint that sends no secret.
///
/// A plain reachability answer does not say whose server answered, so it never decides that a home address may get
/// the token or the API key: the OpenJournal home address uses `ProofProbe`, and Immich's home address uses
/// `immichOnProvenServer(_:ping:)`. `openJournal` is for showing whether an address answers at all.
public enum HealthProbe {
    /// A probe that has no answer by then counts as "not reachable".
    public static let timeout: Duration = .milliseconds(1500)

    /// The one session all probes share by default.
    public static let session = makeSession()

    /// A session for probes: no cache, no cookies, no waiting for a network, short timeouts, and no redirects.
    public static func makeSession() -> URLSession {
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = seconds
        configuration.timeoutIntervalForResource = seconds
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: RedirectGuard.noRedirects, delegateQueue: nil)
    }

    /// The OpenJournal server answers `GET /v1/health` with `"ok": true`.
    public static func openJournal(
        session: URLSession = session, timeout: Duration = timeout
    ) -> @Sendable (URL) async -> Bool {
        { url in
            await withTimeout(timeout) { await OpenJournalClient(baseURL: url, token: nil, session: session).isHealthy() }
        }
    }

    /// Immich answers `GET /api/server/ping` with `{"res":"pong"}`.
    public static func immich(
        session: URLSession = session, timeout: Duration = timeout
    ) -> @Sendable (URL) async -> Bool {
        { url in
            await withTimeout(timeout) { await ImmichClient(baseURL: url, apiKey: "", session: session).ping() }
        }
    }

    /// The probe for Immich's home address. Immich cannot prove it is the user's own, so its home address is used
    /// only when its host is the host of the OpenJournal home address, while `server` (whose probe is
    /// `ProofProbe`) picks that proven home address, and when Immich answers `ping` there.
    public static func immichOnProvenServer(
        _ server: EndpointSelector, ping: @escaping @Sendable (URL) async -> Bool = immich()
    ) -> @Sendable (URL) async -> Bool {
        { url in
            guard let serverHome = await server.home, HomeAddress.sameHost(url, serverHome) else { return false }
            guard await server.current() == serverHome else { return false }
            return await ping(url)
        }
    }

    /// `body`'s answer, or false when it has none within `timeout`. The body is cancelled then.
    static func withTimeout(_ timeout: Duration, _ body: @escaping @Sendable () async -> Bool) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await body() }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}
