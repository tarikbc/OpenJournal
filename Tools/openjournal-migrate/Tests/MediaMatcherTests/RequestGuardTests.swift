import Foundation
import Testing

@testable import MediaMatcher

private func request(_ text: String) -> HTTPRequest {
    guard case .complete(let r, _) = HTTPRequest.parse(Data(text.utf8)) else {
        fatalError("not a complete request: \(text)")
    }
    return r
}

@Suite struct RequestGuardTests {
    let token = "0123456789abcdef0123456789abcdef"
    var guardian: RequestGuard { RequestGuard(port: 51234, token: token) }
    let host = "Host: 127.0.0.1:51234\r\n"

    func get(_ path: String, headers: String? = nil) -> RequestGuard.Verdict {
        guardian.check(request("GET \(path) HTTP/1.1\r\n\(headers ?? host)\r\n"))
    }

    func post(_ path: String, headers: String) -> RequestGuard.Verdict {
        let body = #"{"item": 1, "choice": "c0"}"#
        return guardian.check(
            request("POST \(path) HTTP/1.1\r\n\(headers)Content-Length: \(body.utf8.count)\r\n\r\n\(body)"))
    }

    @Test func pageAndApiNeedTheToken() {
        #expect(get("/\(token)/") == .allow(method: "GET", path: "/"))
        #expect(get("/\(token)") == .allow(method: "GET", path: ""))
        #expect(get("/\(token)/api/state?x=1") == .allow(method: "GET", path: "/api/state"))
        #expect(get("/\(token)/img/i/3") == .allow(method: "GET", path: "/img/i/3"))
        // Without the token, or with another one, nothing is there.
        for path in [
            "/", "/api/state", "/\(token.dropLast())/", "/\(token)x/", "/x\(token)/", "//\(token)/",
            "/\(token.uppercased())/", "/0123456789abcdef0123456789abcdee/", "*",
        ] {
            #expect(get(path) == .reject(404), "\(path)")
        }
    }

    @Test func hostMustBeThisServer() {
        for headers in [
            "Host: localhost:51234\r\n", "Host: 127.0.0.1:51235\r\n", "Host: 127.0.0.1\r\n",
            "Host: evil.example:51234\r\n", "Host: 127.0.0.1:51234.evil.example\r\n", "",
            "Host: 127.0.0.1:51234\r\nHost: evil.example\r\n",
        ] {
            #expect(get("/\(token)/", headers: headers) == .reject(403), "\(headers)")
        }
        // Header names are case-insensitive.
        #expect(get("/\(token)/", headers: "host: 127.0.0.1:51234\r\n") == .allow(method: "GET", path: "/"))
    }

    @Test func postsNeedJSONAndThisOrigin() {
        let path = "/\(token)/api/decide"
        let json = "Content-Type: application/json\r\n"
        let ok = RequestGuard.Verdict.allow(method: "POST", path: "/api/decide")
        #expect(post(path, headers: host + json) == ok)
        #expect(post(path, headers: host + "Content-Type: application/json; charset=utf-8\r\n") == ok)
        #expect(post(path, headers: host + json + "Origin: http://127.0.0.1:51234\r\n") == ok)
        // A form or plain text (what another site can send without asking) is refused.
        for type in ["", "Content-Type: text/plain\r\n", "Content-Type: application/x-www-form-urlencoded\r\n",
                     "Content-Type: multipart/form-data; boundary=x\r\n", "Content-Type: application/jsonx\r\n"] {
            #expect(post(path, headers: host + type) == .reject(415), "\(type)")
        }
        // Another origin is refused.
        for origin in ["Origin: http://evil.example\r\n", "Origin: null\r\n", "Origin: http://localhost:51234\r\n",
                       "Origin: https://127.0.0.1:51234\r\n", "Origin: http://127.0.0.1:51235\r\n"] {
            #expect(post(path, headers: host + json + origin) == .reject(403), "\(origin)")
        }
        // The token and the host come first.
        #expect(post("/api/decide", headers: host + json) == .reject(404))
        #expect(post(path, headers: "Host: evil.example\r\n" + json) == .reject(403))
    }

    @Test func otherMethodsAreRefused() {
        for method in ["PUT", "DELETE", "OPTIONS", "PATCH", "HEAD"] {
            let r = request("\(method) /\(token)/api/decide HTTP/1.1\r\n\(host)\r\n")
            #expect(guardian.check(r) == .reject(405), "\(method)")
        }
    }

    @Test func tokensAreRandom128Bit() {
        let a = RequestGuard.newToken(), b = RequestGuard.newToken()
        #expect(a.count == 32 && b.count == 32 && a != b)
        #expect(a.allSatisfy { "0123456789abcdef".contains($0) })
    }

    @Test func parserWaitsForTheWholeRequestAndLimitsIt() {
        let head = "POST /x HTTP/1.1\r\nHost: 127.0.0.1:1\r\nContent-Length: 5\r\n\r\n"
        #expect(HTTPRequest.parse(Data("GET / HTTP/1.1\r\nHost: a".utf8)) == .incomplete)
        #expect(HTTPRequest.parse(Data((head + "abc").utf8)) == .incomplete)
        guard case .complete(let r, let used) = HTTPRequest.parse(Data((head + "abcdeXYZ").utf8)) else {
            Issue.record("not complete")
            return
        }
        #expect(r.method == "POST" && r.target == "/x" && r.body == Data("abcde".utf8))
        #expect(used == head.utf8.count + 5)
        #expect(r.headers("host") == ["127.0.0.1:1"] && r.header("content-length") == "5")
        // Limits and malformed requests.
        #expect(HTTPRequest.parse(Data(("GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 20_000)).utf8)) == .invalid(431))
        #expect(HTTPRequest.parse(Data("POST /x HTTP/1.1\r\nContent-Length: 999999\r\n\r\n".utf8)) == .invalid(413))
        #expect(HTTPRequest.parse(Data("POST /x HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8)) == .invalid(400))
        #expect(HTTPRequest.parse(Data("POST /x HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n".utf8)) == .invalid(400))
        #expect(HTTPRequest.parse(Data("POST /x HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)) == .invalid(501))
        #expect(HTTPRequest.parse(Data("GARBAGE\r\n\r\n".utf8)) == .invalid(400))
        #expect(HTTPRequest.parse(Data("GET / HTTP/1.1\r\n folded: x\r\n\r\n".utf8)) == .invalid(400))
        #expect(HTTPRequest.parse(Data("GET / HTTP/1.1\r\nNoColon\r\n\r\n".utf8)) == .invalid(400))
    }

    @Test func responsesCarryTheStrictPolicyAndNoCORS() {
        let data = HTTPResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data("<p>".utf8)).data
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        // Videos play from this server only (media-src 'self'); nothing else is allowed in.
        #expect(text.contains("Content-Security-Policy: default-src 'none'; img-src 'self' blob:; media-src 'self'; script-src 'self'; style-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'\r\n"))
        #expect(text.contains("Content-Length: 3\r\n") && text.contains("Cache-Control: no-store\r\n"))
        #expect(text.contains("X-Content-Type-Options: nosniff\r\n") && text.contains("Referrer-Policy: no-referrer\r\n"))
        #expect(text.contains("Connection: close\r\n") && text.hasSuffix("\r\n\r\n<p>"))
        #expect(!text.lowercased().contains("access-control"))
    }

    @Test func extraHeadersAndAStreamedHead() {
        var r = HTTPResponse(status: 206, contentType: "video/mp4", headers: [("Content-Range", "bytes 0-1/9"), ("X-Bad", "a\r\nSet-Cookie: x")])
        let head = String(decoding: r.head(length: 2), as: UTF8.self)
        #expect(head.hasPrefix("HTTP/1.1 206 Partial Content\r\n") && head.contains("Content-Length: 2\r\n"))
        #expect(head.contains("Content-Range: bytes 0-1/9\r\n") && head.hasSuffix("Connection: close\r\n\r\n"))
        // A value with a line break is never written.
        #expect(!head.contains("X-Bad") && !head.contains("Set-Cookie"))
        // Without a length the body ends when the connection closes.
        r.headers = []
        #expect(!String(decoding: r.head(length: nil), as: UTF8.self).contains("Content-Length"))
        #expect(String(decoding: HTTPResponse.text(416).data, as: UTF8.self).hasPrefix("HTTP/1.1 416 Range Not Satisfiable\r\n"))
    }
}
