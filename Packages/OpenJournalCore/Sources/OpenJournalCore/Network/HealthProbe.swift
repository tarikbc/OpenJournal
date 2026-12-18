import Foundation

/// Reachability probes for `EndpointSelector`: a quick request to a public endpoint that sends no secret.
public enum HealthProbe {
    /// A probe that has no answer by then counts as "not reachable".
    public static let timeout: Duration = .milliseconds(1500)

    /// A session for probes: no cache, no cookies, no waiting for a network, and short timeouts.
    public static func makeSession() -> URLSession {
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = seconds
        configuration.timeoutIntervalForResource = seconds
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    /// The OpenJournal server answers `GET /v1/health` with `"ok": true`.
    public static func openJournal(
        session: URLSession = makeSession(), timeout: Duration = timeout
    ) -> @Sendable (URL) async -> Bool {
        { url in
            await withTimeout(timeout) { await OpenJournalClient(baseURL: url, token: nil, session: session).isHealthy() }
        }
    }

    /// Immich answers `GET /api/server/ping` with `{"res":"pong"}`.
    public static func immich(
        session: URLSession = makeSession(), timeout: Duration = timeout
    ) -> @Sendable (URL) async -> Bool {
        { url in
            await withTimeout(timeout) { await ImmichClient(baseURL: url, apiKey: "", session: session).ping() }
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
