import Foundation

/// One HTTP/1.1 request, as the review server reads it. Header names are lower case.
public struct HTTPRequest: Equatable, Sendable {
    public let method: String
    /// The request target as sent, for example `/<token>/api/state?x=1`.
    public let target: String
    let fields: [(name: String, value: String)]
    public let body: Data

    public static func == (a: HTTPRequest, b: HTTPRequest) -> Bool {
        a.method == b.method && a.target == b.target && a.body == b.body
            && a.fields.map(\.name) == b.fields.map(\.name)
            && a.fields.map(\.value) == b.fields.map(\.value)
    }

    /// Every value of header `name` (lower case), in order.
    public func headers(_ name: String) -> [String] {
        fields.filter { $0.name == name }.map(\.value)
    }

    /// The value of header `name` when it is sent exactly once.
    public func header(_ name: String) -> String? {
        let all = headers(name)
        return all.count == 1 ? all[0] : nil
    }

    public static let maxHead = 16 * 1024
    public static let maxBody = 64 * 1024

    public enum Parse: Equatable, Sendable {
        /// More bytes are needed.
        case incomplete
        /// Answer with this status and close.
        case invalid(Int)
        /// A whole request, and the number of bytes it used.
        case complete(HTTPRequest, Int)
    }

    /// Reads one request from the start of `buffer`. Refuses heads over 16 KB (431), bodies
    /// over 64 KB (413), chunked bodies (501), and malformed lines (400).
    public static func parse(_ buffer: Data) -> Parse {
        let bytes = [UInt8](buffer)
        let end: Int? = bytes.count < 4 ? nil : (0...(bytes.count - 4)).first { i in
            bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10
        }
        guard let end else { return bytes.count > maxHead ? .invalid(431) : .incomplete }
        guard end <= maxHead else { return .invalid(431) }
        guard let head = String(bytes: bytes[0..<end], encoding: .utf8) else { return .invalid(400) }
        var lines = head.components(separatedBy: "\r\n")
        let parts = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty,
            parts[0].allSatisfy({ $0.isASCII && $0.isUppercase }),
            parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0"
        else { return .invalid(400) }
        var fields: [(name: String, value: String)] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), line.first != " ", line.first != "\t" else {
                return .invalid(400)
            }
            let name = line[..<colon]
            guard !name.isEmpty, !name.contains(" ") else { return .invalid(400) }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            fields.append((name.lowercased(), value))
        }
        let request = { (body: Data) in
            HTTPRequest(method: String(parts[0]), target: String(parts[1]), fields: fields, body: body)
        }
        if !request(Data()).headers("transfer-encoding").isEmpty { return .invalid(501) }
        let lengths = request(Data()).headers("content-length")
        guard lengths.count <= 1 else { return .invalid(400) }
        var length = 0
        if let text = lengths.first {
            guard !text.isEmpty, text.allSatisfy(\.isASCII), text.allSatisfy(\.isNumber), text.count < 10,
                let n = Int(text)
            else { return .invalid(400) }
            guard n <= maxBody else { return .invalid(413) }
            length = n
        }
        let start = end + 4
        guard bytes.count >= start + length else { return .incomplete }
        return .complete(request(Data(bytes[start..<(start + length)])), start + length)
    }
}

/// The checks every request to the review server passes before it is served:
///
/// 1. `Host` is exactly `127.0.0.1:<port>` (a page of another site that renames itself to this
///    address, DNS rebinding, gets 403).
/// 2. The path starts with `/<token>`, a random 128-bit value the command prints (404 without).
/// 3. Only GET and POST (405).
/// 4. A POST is `Content-Type: application/json` (415), which another site cannot send
///    without asking first (and this server never says yes: it sends no CORS headers), and
///    its `Origin`, when sent, is `http://127.0.0.1:<port>` (403).
public struct RequestGuard: Sendable {
    public enum Verdict: Equatable, Sendable {
        /// `path` is the part after the token: "" for the bare token, else it starts with `/`.
        case allow(method: String, path: String)
        case reject(Int)
    }

    public let port: UInt16
    public let token: String

    public init(port: UInt16, token: String) {
        self.port = port
        self.token = token
    }

    /// 128 random bits from the system's secure generator, as 32 hex digits.
    public static func newToken() -> String {
        var g = SystemRandomNumberGenerator()
        return (0..<2).map { _ in String(format: "%016llx", g.next() as UInt64) }.joined()
    }

    public func check(_ r: HTTPRequest) -> Verdict {
        let origin = "127.0.0.1:\(port)"
        guard r.header("host") == origin else { return .reject(403) }

        var target = Substring(r.target)
        if let q = target.firstIndex(where: { $0 == "?" || $0 == "#" }) { target = target[..<q] }
        let prefix = "/" + token
        guard target.utf8.count >= prefix.utf8.count,
            Self.same(target.utf8.prefix(prefix.utf8.count), prefix.utf8)
        else { return .reject(404) }
        let path = String(decoding: target.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        guard path.isEmpty || path.hasPrefix("/") else { return .reject(404) }

        guard r.method == "GET" || r.method == "POST" else { return .reject(405) }
        if r.method == "POST" {
            let type = (r.header("content-type") ?? "").split(separator: ";").first
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard type == "application/json" else { return .reject(415) }
            let origins = r.headers("origin")
            guard origins.isEmpty || origins == ["http://\(origin)"] else { return .reject(403) }
        }
        return .allow(method: r.method, path: path)
    }

    /// Compares in time that does not depend on where the bytes differ.
    private static func same(_ a: some Collection<UInt8>, _ b: some Collection<UInt8>) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}

/// A response with the review server's fixed safety headers: a strict
/// Content-Security-Policy (nothing from the network; only this server's own script, style,
/// pictures and videos, and in-memory copies of the pictures as `blob:` URLs), no caching (no
/// private photo lands in the browser's disk cache), no sniffing, no referrer, no framing, and no
/// CORS headers.
public struct HTTPResponse: Sendable {
    public static let policy =
        "default-src 'none'; img-src 'self' blob:; media-src 'self'; script-src 'self'; style-src 'self'; "
        + "connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

    public var status: Int
    public var contentType: String
    public var body: Data
    public var location: String?
    /// More headers, such as `Accept-Ranges` and `Content-Range`. Values never hold a line break.
    public var headers: [(name: String, value: String)]

    public init(
        status: Int, contentType: String = "text/plain; charset=utf-8", body: Data = Data(), location: String? = nil,
        headers: [(name: String, value: String)] = []
    ) {
        self.status = status
        self.contentType = contentType
        self.body = body
        self.location = location
        self.headers = headers
    }

    public static func text(_ status: Int, _ text: String? = nil) -> HTTPResponse {
        HTTPResponse(status: status, body: Data((text ?? reason(status)).utf8))
    }

    public static func json(_ data: Data, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 302: return "Found"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Content Too Large"
        case 415: return "Unsupported Media Type"
        case 416: return "Range Not Satisfiable"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }

    public var data: Data {
        head(length: Int64(body.count)) + body
    }

    /// The status line and headers, for a body of `length` bytes sent after them. Without a
    /// length the body ends when the connection closes.
    public func head(length: Int64?) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        if let length { head += "Content-Length: \(length)\r\n" }
        if let location { head += "Location: \(location)\r\n" }
        for (name, value) in headers where !name.contains(where: \.isNewline) && !value.contains(where: \.isNewline) {
            head += "\(name): \(value)\r\n"
        }
        head += "Content-Security-Policy: \(Self.policy)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "Referrer-Policy: no-referrer\r\n"
        head += "X-Frame-Options: DENY\r\n"
        head += "Cross-Origin-Resource-Policy: same-origin\r\n"
        head += "Connection: close\r\n\r\n"
        return Data(head.utf8)
    }
}

/// One `Range: bytes=…` request header. Only a single range is taken (browsers send one for a
/// video); anything else is refused with 416.
public enum ByteRange: Equatable, Sendable {
    /// From `start` to `end`, both included.
    case part(start: Int64, end: Int64)
    /// Not one `bytes=` range, or none of it lies in the body: answer 416.
    case unsatisfiable

    /// The first and last byte asked, in a body of `size` bytes.
    public static func parse(_ value: String, size: Int64) -> ByteRange {
        guard let (first, last) = spec(value) else { return .unsatisfiable }
        switch (first, last) {
        case (let a?, let b):
            guard a < size else { return .unsatisfiable }
            return .part(start: a, end: min(b ?? size - 1, size - 1))
        case (nil, let n?):
            guard n > 0, size > 0 else { return .unsatisfiable }
            return .part(start: max(0, size - n), end: size - 1)
        case (nil, nil):
            return .unsatisfiable
        }
    }

    /// The value written plainly (`bytes=0-99`, `bytes=100-`, `bytes=-500`), or nil when it is not
    /// exactly one byte range. For passing a range on without knowing the size.
    public static func normalized(_ value: String) -> String? {
        guard let (first, last) = spec(value) else { return nil }
        return "bytes=\(first.map(String.init) ?? "")-\(last.map(String.init) ?? "")"
    }

    /// `(first, last)`: `a-b`, `a-` (last nil) or `-n` (first nil, last the suffix length).
    private static func spec(_ value: String) -> (Int64?, Int64?)? {
        let text = value.trimmingCharacters(in: .whitespaces)
        guard text.count <= 100, text.lowercased().hasPrefix("bytes=") else { return nil }
        let set = text.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let parts = set.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        func number(_ s: Substring) -> Int64?? {
            let t = s.trimmingCharacters(in: .whitespaces)
            if t.isEmpty { return .some(nil) }
            guard t.count <= 18, t.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int64(t) else { return nil }
            return .some(n)
        }
        guard let first = number(parts[0]), let last = number(parts[1]) else { return nil }
        if let a = first, let b = last, b < a { return nil }
        if first == nil && last == nil { return nil }
        return (first, last)
    }
}
