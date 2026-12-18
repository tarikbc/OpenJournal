import Foundation

/// A request as the stub saw it. `body` is read from `httpBodyStream`, because URLSession moves the body there.
struct RecordedRequest: Sendable {
    let url: URL
    let method: String
    let headers: [String: String]
    let body: Data

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// A canned response. `json` is a convenience for JSON bodies. `failure` fails the request in transport instead.
struct StubResponse: Sendable {
    var status: Int
    var headers: [String: String] = [:]
    var body: Data = Data()
    var error: URLError?
    var redirect: URL?
    /// The URL the response reports, when it differs from the request URL (CFNetwork lowercases the host).
    var responseURL: URL?

    /// A redirect (307 by default) to `url`, with the same method, headers and body.
    static func redirect(to url: URL, status: Int = 307) -> StubResponse {
        var response = StubResponse(status: status, headers: ["Location": url.absoluteString])
        response.redirect = url
        return response
    }

    static func failure(_ code: URLError.Code) -> StubResponse {
        var response = StubResponse(status: 0)
        response.error = URLError(code)
        return response
    }

    init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    init(status: Int, json: String) {
        self.init(status: status, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
    }
}

/// A reusable URLProtocol stub. It holds global state, so suites that use it must be `.serialized`.
/// Call `StubURLProtocol.install(_:)` to set the handler and get a session that uses the stub.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (RecordedRequest) -> StubResponse

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: Handler?
    nonisolated(unsafe) private static var recorded: [RecordedRequest] = []

    /// Clears recorded requests, sets the handler, and returns a session that routes through the stub.
    static func install(_ handler: @escaping Handler) -> URLSession {
        lock.lock()
        self.handler = handler
        recorded = []
        lock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    static var requests: [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let record = RecordedRequest(
            url: request.url!, method: request.httpMethod ?? "GET",
            headers: request.allHTTPHeaderFields ?? [:], body: Self.readBody(of: request))
        Self.lock.lock()
        Self.recorded.append(record)
        let handler = Self.handler
        Self.lock.unlock()
        let response = handler?(record) ?? StubResponse(status: 500)
        if let error = response.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let http = HTTPURLResponse(
            url: response.responseURL ?? record.url, statusCode: response.status, httpVersion: "HTTP/1.1",
            headerFields: response.headers)!
        if let target = response.redirect {
            var next = request
            next.url = target
            if next.httpBody == nil, !record.body.isEmpty { next.httpBody = record.body }
            // The loading system asks the task's delegate. A refused redirect ends with this 3xx response.
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: http)
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}
