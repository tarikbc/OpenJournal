import Foundation

/// A canned HTTP answer.
struct StubReply: Sendable {
    var status: Int
    var body: Data = Data()
    /// Fail with this transport error instead of answering.
    var error: URLError.Code?
    /// Answer with a redirect to this URL (the status should be 3xx).
    var redirect: URL?

    static func failure(_ code: URLError.Code) -> StubReply { StubReply(status: 0, error: code) }
}

/// A URLProtocol stub keyed by host, so suites that run in parallel never share a handler. No request leaves the
/// process: every URL the session loads is answered here, and every request is recorded per host.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> StubReply

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var log: [String: [URLRequest]] = [:]

    /// A fresh host name for `handler`, and a session that routes through the stub.
    static func install(_ handler: @escaping Handler) -> (host: String, session: URLSession) {
        let host = add(handler)
        return (host, session())
    }

    /// Adds one more host to the stub. Any session from `session()` reaches it.
    static func add(_ handler: @escaping Handler) -> String {
        let host = "stub-\(UUID().uuidString.lowercased()).test"
        lock.withLock {
            handlers[host] = handler
            log[host] = []
        }
        return host
    }

    /// Like `ImmichMedia.makeSession()`, but every request goes to the stub.
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    static func requests(_ host: String) -> [URLRequest] {
        lock.withLock { log[host] ?? [] }
    }

    /// The body of a request as the stub gets it: URLSession moves it to `httpBodyStream`. Read it once, in the
    /// handler.
    static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        let handler = Self.lock.withLock { () -> Handler? in
            Self.log[host, default: []].append(request)
            return Self.handlers[host]
        }
        let reply = handler?(request) ?? StubReply(status: 500)
        if let code = reply.error {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        var headers = ["Content-Type": "application/octet-stream"]
        if let target = reply.redirect { headers["Location"] = target.absoluteString }
        let http = HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        if let target = reply.redirect {
            var next = request
            next.url = target
            // The loading system asks the task's delegate. A refused redirect ends with this 3xx response.
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: http)
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
