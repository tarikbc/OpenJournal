import Foundation

/// A service with a home and an away address: gives the client for the address the selector picks, and runs calls
/// with one retry on the away address when the home address fails in transport.
///
/// Only a transport failure (a `URLError` other than `.cancelled`) on the home address is retried. An answer from the
/// server (401, 409 and the like) is never sent again to the other address, and a failure on the away address is
/// thrown as it is.
public struct FailoverEndpoint<Client: Sendable>: Sendable {
    public let selector: EndpointSelector
    private let makeClient: @Sendable (URL) -> Client

    /// `makeClient` makes the client for one address. It is called for each call, so it should be cheap.
    public init(selector: EndpointSelector, makeClient: @escaping @Sendable (URL) -> Client) {
        self.selector = selector
        self.makeClient = makeClient
    }

    /// The client for the address in use now. For calls that cannot go through `perform`, such as media requests.
    public func client() async -> Client {
        makeClient(await selector.current())
    }

    /// Runs `operation` on the address in use now. A transport failure on the home address marks it down and runs
    /// `operation` once more on the away address.
    public func perform<T: Sendable>(_ operation: @Sendable (Client) async throws -> T) async throws -> T {
        try await perform { client, _ in try await operation(client) }
    }

    /// `perform(_:)` that also gives the operation the address its client uses.
    public func perform<T: Sendable>(_ operation: @Sendable (Client, URL) async throws -> T) async throws -> T {
        let url = await selector.current()
        do {
            return try await operation(makeClient(url), url)
        } catch where url != selector.away && Self.isTransportFailure(error) {
            await selector.reportFailure(url)
            return try await operation(makeClient(selector.away), selector.away)
        }
    }

    /// The request did not get an answer from the server. A cancelled request is not a failure of the address.
    static func isTransportFailure(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        return error.code != .cancelled
    }
}

/// The sync engine's server calls with a home and an away address of the same OpenJournal server (same token).
/// A retried `putEntry` is safe: the server accepts an identical retry.
public struct FailoverJournalAPI: JournalAPI {
    public let endpoint: FailoverEndpoint<any JournalAPI>

    public init(selector: EndpointSelector, makeClient: @escaping @Sendable (URL) -> any JournalAPI) {
        endpoint = FailoverEndpoint(selector: selector, makeClient: makeClient)
    }

    public init(selector: EndpointSelector, token: String, session: URLSession = .shared) {
        self.init(selector: selector) { OpenJournalClient(baseURL: $0, token: token, session: session) }
    }

    /// Between pages the pull runs `beforeNextPage`, then checks that the selector still picks the address it
    /// started on. When the network changed, it stops with `OpenJournalAPIError.addressChanged` instead of mixing
    /// pages from two addresses.
    public func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        let selector = endpoint.selector
        return try await endpoint.perform { client, url in
            try await client.allChanges(since: since) {
                try await beforeNextPage()
                guard await selector.current() == url else { throw OpenJournalAPIError.addressChanged }
            }
        }
    }

    /// The feed page by page, with the same check between pages as `allChanges(since:beforeNextPage:)`: the
    /// caller's `beforeNextPage`, then the address check. The pages pass through as the client gives them, so the
    /// sync engine still stores each page in its own step.
    public func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        let selector = endpoint.selector
        return try await endpoint.perform { client, url in
            try await client.changePages(since: since) {
                try await beforeNextPage()
                guard await selector.current() == url else { throw OpenJournalAPIError.addressChanged }
            }
        }
    }

    public func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        try await endpoint.perform { try await $0.putEntry(id: id, revision: revision, blob: blob) }
    }
}

/// Immich with a home and an away address (same API key). `client()` gives the client for the address in use now,
/// for example for thumbnail requests; `perform` runs a call with the retry on the away address.
public typealias ImmichEndpoint = FailoverEndpoint<ImmichClient>

extension FailoverEndpoint where Client == ImmichClient {
    public init(selector: EndpointSelector, apiKey: String, session: URLSession = .shared) {
        self.init(selector: selector) { ImmichClient(baseURL: $0, apiKey: apiKey, session: session) }
    }
}
