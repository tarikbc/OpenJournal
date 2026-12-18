import Foundation

/// Keeps credentials on their origin. Pass it as the task delegate of every request that carries the device token or
/// the Immich API key (`session.data(for: request, delegate: RedirectGuard.sameOrigin)`): a redirect to another
/// scheme, host or port is refused, and the task ends with the 3xx response itself, so an `Authorization` or
/// `x-api-key` header never follows a redirect off the address it was meant for. `OpenJournalClient` and
/// `ImmichClient` do this for every request; media requests (`thumbnailRequest`, `playbackRequest`) must be loaded
/// the same way. Probes use `noRedirects`.
public final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    /// Follows redirects only within the same scheme, host and port.
    public static let sameOrigin = RedirectGuard(allowsSameOrigin: true)
    /// Follows no redirect at all.
    public static let noRedirects = RedirectGuard(allowsSameOrigin: false)

    private let allowsSameOrigin: Bool

    private init(allowsSameOrigin: Bool) {
        self.allowsSameOrigin = allowsSameOrigin
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard allowsSameOrigin, let from = response.url ?? task.currentRequest?.url, let to = request.url,
            Self.isSameOrigin(from, to)
        else { return nil }
        return request
    }

    /// Same scheme, host (case ignored) and port (a missing port is the scheme's default).
    static func isSameOrigin(_ a: URL, _ b: URL) -> Bool {
        guard let first = Origin(a), let second = Origin(b) else { return false }
        return first == second
    }

    private struct Origin: Equatable {
        let scheme: String
        let host: String
        let port: Int

        init?(_ url: URL) {
            guard let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: true)?.lowercased(),
                !host.isEmpty, let port = url.port ?? Self.defaultPort(scheme)
            else { return nil }
            self.scheme = scheme
            self.host = host
            self.port = port
        }

        static func defaultPort(_ scheme: String) -> Int? {
            switch scheme {
            case "http": 80
            case "https": 443
            default: nil
            }
        }
    }
}
