import AppleJournalExport
import Foundation
import Network
import OpenJournalCore
import Testing

@testable import MediaMatcher

/// A running review server over a small synthetic journal: 03-03 has `Late` (photos from the
/// empty 03-02) and `Same`; 03-04 has `Walk` with one photo in review.
private struct LiveReview {
    let root = tempFolder("oj-serve-export")
    let out = tempFolder("oj-serve-out")
    let server: ReviewServer
    let url: URL
    let port: UInt16
    let session = URLSession(configuration: .ephemeral)

    init(readTimeout: TimeInterval = 30, client: ImmichClient? = nil, imageSession: URLSession? = nil) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        for (i, id) in ["L1", "S1", "W1"].enumerated() {
            try TestPictures.jpeg(seed: i, width: 1600, height: 1200).write(to: root.appendingPathComponent("Resources/\(id).jpg"))
        }
        let thumb = VisionComparer.thumbnailFile(cache: out.appendingPathComponent("cache"), immichAssetId: "C1")
        try fm.createDirectory(at: thumb.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TestPictures.jpeg(seed: 0, width: 250, height: 188).write(to: thumb)
        func photo(_ id: String) -> ExportAsset {
            ExportAsset(id: id, kind: .photo, file: "Resources/\(id).jpg", sidecar: nil)
        }
        let late = "Entries/2026-03-03_Late.html", same = "Entries/2026-03-03_Same.html"
        let walk = "Entries/2026-03-04_Walk.html"
        let entries = [
            ExportEntry(sourceFile: "Entries/2026-03-01.html", day: "2026-03-01", title: nil, assets: []),
            ExportEntry(sourceFile: late, day: "2026-03-03", title: "Late", assets: [photo("L1")]),
            ExportEntry(sourceFile: same, day: "2026-03-03", title: "Same", assets: [photo("S1")]),
            ExportEntry(sourceFile: walk, day: "2026-03-04", title: "Walk <script>", assets: [photo("W1")]),
        ]
        let results = [
            MatchResult(entryFile: late, assetId: "L1", status: .matched, immichAssetId: "IL", method: .time, immichLocalDateTime: "2026-03-02T23:00:00.000Z"),
            MatchResult(entryFile: same, assetId: "S1", status: .matched, immichAssetId: "IS", method: .time, immichLocalDateTime: "2026-03-03T09:00:00.000Z"),
            MatchResult(entryFile: walk, assetId: "W1", status: .review, candidates: ["C1", "C2"], timeDiff: 0, suggested: "C1"),
        ]
        let state = ReviewState(entries: entries, results: results, decisions: DecisionsFile(matches: "sha"))
        let pictures = ReviewPictures(
            exportRoot: root, out: out, client: client, session: imageSession ?? URLSession(configuration: .ephemeral))
        server = try ReviewServer(state: state, out: out, pictures: pictures, readTimeout: readTimeout)
        url = try await server.start()
        port = UInt16(url.port!)
    }

    func get(_ path: String) async throws -> (Data, HTTPURLResponse) {
        let target = path.isEmpty ? url : URL(string: path, relativeTo: url)!
        let (data, response) = try await session.data(from: target)
        return (data, response as! HTTPURLResponse)
    }

    func post(_ path: String, _ json: String) async throws -> (Data, HTTPURLResponse) {
        var r = URLRequest(url: URL(string: path, relativeTo: url)!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data(json.utf8)
        let (data, response) = try await session.data(for: r)
        return (data, response as! HTTPURLResponse)
    }

    /// Sends `text` as is over a new TCP connection and returns everything the server sends back:
    /// up to the end of the answer, or what came before the connection failed, waited or was
    /// cancelled (at the latest after 30 s).
    func raw(_ text: String) async -> String {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let queue = DispatchQueue(label: "raw-client")
        let received = Received()
        let bytes = await withCheckedContinuation { (c: CheckedContinuation<Data, Never>) in
            @Sendable func finish() {
                if received.finish() { c.resume(returning: received.data) }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .failed, .waiting, .cancelled: finish()
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 30) { connection.cancel() }
            connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
            @Sendable func read() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, error in
                    if let data { received.append(data) }
                    if done || error != nil { finish() } else { read() }
                }
            }
            read()
        }
        connection.cancel()
        return String(decoding: bytes, as: UTF8.self)
    }

    var decisions: String? {
        try? String(contentsOf: DecisionStore.file(out: out), encoding: .utf8)
    }
}

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var finished = false
    func append(_ d: Data) { lock.withLock { bytes.append(d) } }
    var data: Data { lock.withLock { bytes } }
    /// True the first time only: the answer is resumed once.
    func finish() -> Bool {
        lock.withLock {
            defer { finished = true }
            return !finished
        }
    }
}

/// Puts a waiting start into `server` (as `start()` does), runs `change`, and returns the error the
/// start ended with: nil when `change` did not end it (the start is then ended here).
private func pendingStart(_ server: ReviewServer, then change: () -> Void) async -> (any Error)? {
    do {
        _ = try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            server.ready.withLock { $0 = c }
            change()
            server.ready.withLock { $0.take() }?.resume(returning: 0)
        }
        return nil
    } catch {
        return error
    }
}

/// Waits up to 5 s for the listener of `server` to be cancelled.
private func listenerCancelled(_ server: ReviewServer) async throws -> Bool {
    for _ in 0..<50 {
        if server.listener.state == .cancelled { return true }
        try await Task.sleep(for: .milliseconds(100))
    }
    return server.listener.state == .cancelled
}

@Suite(.serialized, .timeLimit(.minutes(2))) struct ReviewServerTests {
    @Test func servesThePageWithTheStrictPolicyAndNothingExternal() async throws {
        let live = try await LiveReview()
        defer { live.server.stop() }
        #expect(live.url.absoluteString == "http://127.0.0.1:\(live.port)/\(live.server.token)/")
        let (page, response) = try await live.get("")
        #expect(response.statusCode == 200)
        #expect(response.value(forHTTPHeaderField: "Content-Security-Policy") == HTTPResponse.policy)
        #expect(response.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == nil)
        let html = String(decoding: page, as: UTF8.self)
        #expect(html.contains(#"<script src="app.js" defer></script>"#) && html.contains(#"href="app.css""#))
        let (css, _) = try await live.get("app.css")
        let (js, jsResponse) = try await live.get("app.js")
        #expect(jsResponse.value(forHTTPHeaderField: "Content-Type") == "text/javascript; charset=utf-8")
        for text in [html, String(decoding: css, as: UTF8.self), String(decoding: js, as: UTF8.self)] {
            #expect(!text.lowercased().contains("http://") && !text.lowercased().contains("https://"))
            #expect(!text.contains("//cdn") && !text.contains("@import") && !text.contains("url("))
        }
        let script = String(decoding: js, as: UTF8.self)
        // Text only ever goes in as text.
        #expect(!script.contains("innerHTML") && !script.contains("outerHTML") && !script.contains("insertAdjacentHTML"))
        #expect(!script.contains("eval(") && !script.contains("document.write") && !script.contains("new Function"))
        // Back follows the items shown; a held key decides once; a failed picture is retried once.
        #expect(script.contains("shown.pop()") && script.contains("ev.repeat") && script.contains("old.failed && !old.retried"))
        // No inline script or handler the policy would have to allow.
        #expect(html.components(separatedBy: "<script").count == 2)
        #expect(html.range(of: #"\son[a-z]+="#, options: .regularExpression) == nil)
        // The bare token sends the browser to the page.
        let bare = await live.raw("GET /\(live.server.token) HTTP/1.1\r\nHost: 127.0.0.1:\(live.port)\r\n\r\n")
        #expect(bare.hasPrefix("HTTP/1.1 302") && bare.contains("Location: /\(live.server.token)/\r\n"))
    }

    @Test func eachChoiceIsWrittenToDecisionsJSON() async throws {
        let live = try await LiveReview()
        defer { live.server.stop() }
        let (data, _) = try await live.get("api/state")
        let state = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let items = try #require(state["items"] as? [[String: Any]])
        #expect(items.map { $0["type"] as? String } == ["move", "photo"])
        #expect(state["start"] as? Int == 0)
        // Titles travel as JSON text; the page sets them with textContent.
        #expect(items[1]["title"] as? String == "Walk <script>")
        #expect(items[0]["to"] as? String == "Monday, Mar 2, 2026" && items[0]["strong"] as? Bool == true)
        #expect(live.decisions == nil)

        let (moved, r1) = try await live.post("api/decide", #"{"item": 0, "choice": "move"}"#)
        #expect(r1.statusCode == 200)
        let answer = try #require(try JSONSerialization.jsonObject(with: moved) as? [String: Any])
        #expect(answer["choice"] as? String == "move")
        #expect((answer["counts"] as? [String: Int])?["datesLeft"] == 0)
        let file = try #require(live.decisions)
        #expect(file.contains(#""schema" : 2"#) && file.contains(#""to" : "2026-03-02""#))

        _ = try await live.post("api/decide", #"{"item": 1, "choice": "c0"}"#)
        let saved = try DecisionStore.load(out: live.out, matches: "sha").decisions
        #expect(saved.media == [MediaDecision(kind: .review, entryFile: "Entries/2026-03-04_Walk.html", assetId: "W1", immichAssetId: "C1")])
        // A bad choice or body changes nothing.
        let before = live.decisions
        for body in [#"{"item": 1, "choice": "c5"}"#, #"{"item": 7, "choice": "keep"}"#, "not json", "{}"] {
            let (_, r) = try await live.post("api/decide", body)
            #expect(r.statusCode == 400, "\(body)")
        }
        #expect(live.decisions == before)
        // The page sees its choices again (Back, or a reload).
        let (again, _) = try await live.get("api/state")
        let reloaded = try #require(try JSONSerialization.jsonObject(with: again) as? [String: Any])
        #expect((reloaded["items"] as? [[String: Any]])?.map { $0["choice"] as? String } == ["move", "c0"])
        #expect(reloaded["start"] is NSNull)
    }

    @Test func refusesRequestsFromAnywhereElse() async throws {
        let live = try await LiveReview()
        defer { live.server.stop() }
        let token = live.server.token
        let host = "Host: 127.0.0.1:\(live.port)\r\n"
        let body = #"{"item": 0, "choice": "move"}"#
        func post(_ headers: String) -> String {
            "POST /\(token)/api/decide HTTP/1.1\r\n\(headers)Content-Length: \(body.utf8.count)\r\n\r\n\(body)"
        }
        #expect(await live.raw("GET /\(token)/ HTTP/1.1\r\nHost: evil.example:\(live.port)\r\n\r\n").hasPrefix("HTTP/1.1 403"))
        #expect(await live.raw("GET /\(token)/ HTTP/1.1\r\nHost: localhost:\(live.port)\r\n\r\n").hasPrefix("HTTP/1.1 403"))
        #expect(await live.raw("GET /api/state HTTP/1.1\r\n\(host)\r\n").hasPrefix("HTTP/1.1 404"))
        #expect(await live.raw("GET / HTTP/1.1\r\n\(host)\r\n").hasPrefix("HTTP/1.1 404"))
        #expect(await live.raw(post(host + "Content-Type: text/plain\r\n")).hasPrefix("HTTP/1.1 415"))
        #expect(await live.raw(post(host + "Content-Type: application/json\r\nOrigin: http://evil.example\r\n")).hasPrefix("HTTP/1.1 403"))
        #expect(await live.raw("OPTIONS /\(token)/api/decide HTTP/1.1\r\n\(host)Origin: http://evil.example\r\n\r\n").hasPrefix("HTTP/1.1 405"))
        #expect(await live.raw("GET /\(token)/api/decide HTTP/1.1\r\n\(host)\r\n").hasPrefix("HTTP/1.1 405"))
        #expect(live.decisions == nil)
        // The page's own request, with its origin, is taken; no CORS header is ever sent.
        let ok = await live.raw(post(host + "Content-Type: application/json\r\nOrigin: http://127.0.0.1:\(live.port)\r\n"))
        #expect(ok.hasPrefix("HTTP/1.1 200") && !ok.lowercased().contains("access-control"))
        #expect(live.decisions != nil)
    }

    @Test func servesOnlyTheItemsPictures() async throws {
        let live = try await LiveReview()
        defer { live.server.stop() }
        let (journal, r) = try await live.get("img/j/0")
        #expect(r.statusCode == 200 && r.value(forHTTPHeaderField: "Content-Type") == "image/jpeg" && !journal.isEmpty)
        // Candidate C1 has a thumbnail from the match run; C2 has no picture at all.
        let (_, c1) = try await live.get("img/i/0")
        #expect(c1.statusCode == 200)
        for path in ["img/i/1", "img/j/99", "img/i/-1", "img/j/01", "img/x/0", "img/j/0/x", "img/j/"] {
            let (_, nope) = try await live.get(path)
            #expect(nope.statusCode == 404, "\(path)")
        }
        // Dot segments reach the router as sent (a browser would fold them first): nothing.
        let token = live.server.token
        for path in ["/\(token)/../run.json", "/\(token)/img/j/../../run.json", "/\(token)/img/../matches.json", "/\(token)/./app.js"] {
            let answer = await live.raw("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(live.port)\r\n\r\n")
            #expect(answer.hasPrefix("HTTP/1.1 404"), "\(path)")
        }
        #expect(FileManager.default.fileExists(atPath: live.out.appendingPathComponent("cache/review").path))
    }

    @Test(.timeLimit(.minutes(1))) func theTimeLimitIsOnlyForReadingTheRequest() async throws {
        // Immich answers after 1 s; the server allows 0.5 s to read a request.
        let preview = TestPictures.jpeg(seed: 0, width: 1440, height: 1080)
        let (host, session) = StubURLProtocol.install { _ in StubReply(status: 200, body: preview, delay: 1) }
        let client = ImmichClient(baseURL: URL(string: "https://\(host)")!, apiKey: "test-key", session: session)
        let live = try await LiveReview(readTimeout: 0.5, client: client, imageSession: session)
        defer { live.server.stop() }
        // Serving may take longer than reading: the slow preview still arrives.
        let (data, r) = try await live.get("img/i/0")
        #expect(r.statusCode == 200 && data == preview)
        // A connection that sends nothing is closed.
        let start = Date()
        let idle = await live.raw("")
        #expect(idle.isEmpty && Date().timeIntervalSince(start) < 10)
    }

    @Test func waitingWhileStartingEndsTheStart() async throws {
        let live = try await LiveReview()
        defer { live.server.stop() }
        let error = await pendingStart(live.server) {
            live.server.listenerChanged(to: .waiting(.posix(.ENETDOWN)))
        }
        #expect(error as? NWError == .posix(.ENETDOWN))
        #expect(try await listenerCancelled(live.server))
    }

    @Test func waitingDuringTheReviewKeepsThePage() async throws {
        let live = try await LiveReview()
        defer { live.server.stop() }
        // The start is over: a later `.waiting` changes nothing.
        live.server.listenerChanged(to: .waiting(.posix(.ENETDOWN)))
        let (_, response) = try await live.get("")
        #expect(response.statusCode == 200)
        #expect(live.server.listener.state == .ready)
    }

    @Test func aStartPastTheDeadlineEnds() async throws {
        #expect(ReviewServer.startDeadline == 10)
        let live = try await LiveReview()
        defer { live.server.stop() }
        let error = await pendingStart(live.server) { live.server.startTimedOut() }
        #expect(error as? NWError == .posix(.ETIMEDOUT))
        #expect(try await listenerCancelled(live.server))
        // After the start, the deadline changes nothing.
        let other = try await LiveReview()
        defer { other.server.stop() }
        other.server.startTimedOut()
        #expect(other.server.listener.state == .ready)
    }

    @Test func doneEndsTheReview() async throws {
        let live = try await LiveReview()
        let (data, r) = try await live.post("api/done", "{}")
        #expect(r.statusCode == 200)
        let answer = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((answer["counts"] as? [String: Int])?["photos"] == 1)
        await live.server.finished()
        live.server.stop()
    }
}
