import AppleJournalExport
import Foundation
import Network
import OpenJournalCore
import Testing

@testable import MediaMatcher

// MARK: Fixture

/// One day, 2026-03-04, entry `Walk`: photo P1 (taken at `taken`, candidates C1 and C2),
/// video V1 (taken at `taken`, candidate CV1) and photo N1 without a capture time (candidate C3).
/// Immich has, around that day: photos near and far, a trashed photo, a video, and a live photo
/// with its video part.
private enum Day {
    static let walk = "Entries/2026-03-04_Walk.html"
    static let taken = ISO8601DateFormatter().date(from: "2026-03-04T15:00:00Z")!

    static func entries(withNoDatePhoto: Bool = true) -> [ExportEntry] {
        func asset(_ id: String, _ kind: AssetKind, _ ext: String, dated: Bool = true) -> ExportAsset {
            ExportAsset(
                id: id, kind: kind, file: "Resources/\(id).\(ext)",
                sidecar: dated ? Sidecar(date: taken) : nil)
        }
        var assets = [asset("P1", .photo, "jpg"), asset("V1", .video, "mov")]
        if withNoDatePhoto { assets.append(asset("N1", .photo, "jpg", dated: false)) }
        return [ExportEntry(sourceFile: walk, day: "2026-03-04", title: "Walk", assets: assets)]
    }

    static func results(withNoDatePhoto: Bool = true) -> [MatchResult] {
        var r = [
            MatchResult(entryFile: walk, assetId: "P1", status: .review, candidates: ["C1", "C2"], timeDiff: 0),
            MatchResult(entryFile: walk, assetId: "V1", status: .review, candidates: ["CV1"], timeDiff: 0),
        ]
        if withNoDatePhoto {
            r.append(MatchResult(entryFile: walk, assetId: "N1", status: .review, candidates: ["C3"]))
        }
        return r
    }

    static func state(withNoDatePhoto: Bool = true, decisions: DecisionsFile = DecisionsFile(matches: "sha")) -> ReviewState {
        ReviewState(
            entries: entries(withNoDatePhoto: withNoDatePhoto), results: results(withNoDatePhoto: withNoDatePhoto),
            decisions: decisions)
    }

    /// Immich assets as the search endpoint returns them.
    static func immich() -> [[String: Any]] {
        func a(_ id: String, _ minutes: Double, type: String = "IMAGE", extra: [String: Any] = [:]) -> [String: Any] {
            let date = taken.addingTimeInterval(minutes * 60)
            let day = String(ISO8601DateFormatter().string(from: date).prefix(10))
            return FakeImmich.asset(id, at: date, localDay: day, type: type, width: 4032, height: 3024)
                .merging(extra) { $1 }
        }
        return [
            a("C1", 0), a("CV1", 0, type: "VIDEO"),
            a("A5", 5), a("A12", -12), a("LP", 30, extra: ["livePhotoVideoId": "M1"]), a("A2h", 120),
            a("A4h", 240), a("A20h", -20 * 60),
            a("T1", 1, extra: ["isTrashed": true]),
            a("VX", 1, type: "VIDEO"), a("M1", 30, type: "VIDEO"),
            // Two days later: outside every day the search asks for.
            a("AFar", 2 * 24 * 60),
        ]
    }

    static func assets() throws -> [ImmichAsset] {
        try immich().map { try JSONDecoder().decode(ImmichAsset.self, from: JSONSerialization.data(withJSONObject: $0)) }
    }
}

/// The days' assets from memory, with the days asked recorded.
private actor FakeDays: CandidateSource {
    let all: [ImmichAsset]
    var failure: Error?
    private(set) var asked: [String] = []

    init(_ all: [ImmichAsset], failure: Error? = nil) {
        self.all = all
        self.failure = failure
    }

    func fail(_ error: Error?) { failure = error }

    func assets(day: String) async throws -> [ImmichAsset] {
        asked.append(day)
        if let failure { throw failure }
        return all.filter { $0.localDateTime.hasPrefix(day) }
    }
}

// MARK: Show more (the search)

@Suite struct ReviewOffersTests {
    private func offers(_ source: CandidateSource?, state: ReviewState = Day.state()) -> ReviewOffers {
        ReviewOffers(catalog: ReviewCatalog(state: state), state: state, source: source)
    }

    @Test func nearestFirstWithinThreeHoursThenTheWholeDays() async throws {
        let days = FakeDays(try Day.assets())
        let o = offers(days)
        // Item 0 is P1 (a photo): its candidates, the trashed photo and the videos never show.
        let first = try await o.more(item: 0, offset: 0, pick: nil)
        #expect(first.candidates.map(\.id) == ["A5", "A12", "LP", "A2h"])
        #expect(first.candidates.map(\.label) == ["5 min later", "12 min earlier", "30 min later", "2 h later"])
        #expect(first.title == "Within 3 hours" && first.more && first.candidates.allSatisfy { !$0.video })
        let second = try await o.more(item: 0, offset: 4, pick: "A20h")
        #expect(second.candidates.map(\.id) == ["A4h", "A20h"] && !second.more)
        #expect(second.title == "The whole day, ±1 day")
        #expect(second.candidates.map(\.label) == ["4 h later", "20 h earlier"])
        // The saved pick is marked.
        #expect(second.candidates.map(\.picked) == [nil, true])
        // The matcher's days around the capture time and the entry's day, each asked once.
        #expect(await days.asked.sorted() == ["2026-03-03", "2026-03-04", "2026-03-05"])
        _ = try await o.more(item: 0, offset: 0, pick: nil)
        #expect(await days.asked.count == 3)
        // Nothing after the end; the offset is checked.
        #expect(try await o.more(item: 0, offset: 6, pick: nil) == ReviewOffers.Page(candidates: [], title: "The whole day, ±1 day", more: false))
        await #expect(throws: ReviewOffers.Failure.badOffset) { try await o.more(item: 0, offset: 7, pick: nil) }
        await #expect(throws: ReviewOffers.Failure.badOffset) { try await o.more(item: 0, offset: -1, pick: nil) }
    }

    @Test func aVideoGetsVideosButNotLivePhotoParts() async throws {
        let o = offers(FakeDays(try Day.assets()))
        let page = try await o.more(item: 1, offset: 0, pick: nil)
        #expect(page.candidates.map(\.id) == ["VX"] && page.candidates[0].video && page.candidates[0].label == "1 min later")
        #expect(!page.more)
    }

    @Test func withoutACaptureTimeTheEntrysDayComesFirstInTimeOrder() async throws {
        let o = offers(FakeDays(try Day.assets()))
        // Item 2 is N1: no sidecar date. C1 is not its candidate, so it shows.
        let day = try await o.more(item: 2, offset: 0, pick: nil)
        #expect(day.candidates.map(\.id) == ["A12", "C1", "A5", "LP", "A2h", "A4h"])
        #expect(day.title == "On Wed, Mar 4" && day.candidates[0].label == "Wed, Mar 4 · 14:48")
        let around = try await o.more(item: 2, offset: 6, pick: nil)
        #expect(around.candidates.map(\.id) == ["A20h"] && around.title == "The day before and after")
    }

    @Test func numbersAndOffersGrowOnlyWithWhatWasShown() async throws {
        let state = Day.state()
        let catalog = ReviewCatalog(state: state)
        #expect(catalog.immichIds == ["C1", "C2", "CV1", "C3"] && catalog.immichVideos == [false, false, true, false])
        let o = ReviewOffers(catalog: catalog, state: state, source: FakeDays(try Day.assets()))
        #expect(await o.asset(4) == nil)
        #expect(await o.isOffered(item: 0, id: "A5") == false)
        let page = try await o.more(item: 0, offset: 0, pick: nil)
        #expect(page.candidates.map(\.n) == [4, 5, 6, 7])
        #expect(await o.asset(4)?.id == "A5")
        #expect(await o.isOffered(item: 0, id: "A5"))
        // Offered for item 0 only; the next page is not offered before it is shown.
        #expect(await o.isOffered(item: 2, id: "A5") == false)
        #expect(await o.isOffered(item: 0, id: "A4h") == false)
        // An id the page already has keeps its number.
        let n1 = try await o.more(item: 2, offset: 0, pick: nil)
        #expect(n1.candidates.first { $0.id == "C1" }?.n == 0 && n1.candidates.first { $0.id == "A5" }?.n == 4)
        let video = try await o.more(item: 1, offset: 0, pick: nil)
        let vx = try #require(await o.asset(video.candidates[0].n))
        #expect(vx.id == "VX" && vx.video)
    }

    @Test func pagesHoldAtMostTwenty() async throws {
        let many = (0..<25).map { i in
            FakeImmich.asset(
                String(format: "B%02d", i), at: Day.taken.addingTimeInterval(Double(i + 1) * 60), localDay: "2026-03-04",
                width: 4032, height: 3024)
        } + [FakeImmich.asset("Late", at: Day.taken.addingTimeInterval(5 * 3600), localDay: "2026-03-04", width: 1, height: 1)]
        let assets = try many.map { try JSONDecoder().decode(ImmichAsset.self, from: JSONSerialization.data(withJSONObject: $0)) }
        let o = offers(FakeDays(assets))
        let a = try await o.more(item: 0, offset: 0, pick: nil)
        #expect(a.candidates.count == 20 && a.more && a.candidates.first?.id == "B00")
        let b = try await o.more(item: 0, offset: 20, pick: nil)
        // The rest of the 3 hours first, never mixed with the wider search.
        #expect(b.candidates.map(\.id) == ["B20", "B21", "B22", "B23", "B24"] && b.more)
        let c = try await o.more(item: 0, offset: 25, pick: nil)
        #expect(c.candidates.map(\.id) == ["Late"] && !c.more)
    }

    @Test func failuresAreTellableAndNotKept() async throws {
        await #expect(throws: ReviewOffers.Failure.unavailable) { try await offers(nil).more(item: 0, offset: 0, pick: nil) }
        let days = FakeDays(try Day.assets(), failure: ImmichError.unauthorized)
        let o = offers(days)
        await #expect(throws: ReviewOffers.Failure.unknownItem) { try await o.more(item: 9, offset: 0, pick: nil) }
        await #expect(throws: ReviewOffers.Failure.refused) { try await o.more(item: 0, offset: 0, pick: nil) }
        await days.fail(URLError(.timedOut))
        await #expect(throws: ReviewOffers.Failure.immich) { try await o.more(item: 0, offset: 0, pick: nil) }
        await days.fail(nil)
        #expect(try await o.more(item: 0, offset: 0, pick: nil).candidates.count == 4)
    }

    @Test func timeLabels() {
        #expect(ReviewOffers.apart(0.2) == "same second")
        #expect(ReviewOffers.apart(-42) == "42 s earlier")
        #expect(ReviewOffers.apart(-12 * 60) == "12 min earlier")
        #expect(ReviewOffers.apart(3590) == "1 h later")
        #expect(ReviewOffers.apart(-(2 * 3600 + 5 * 60)) == "2 h 5 min earlier")
        #expect(ReviewOffers.apart(3 * 86400) == "3 days later")
    }
}

// MARK: Ranges

@Suite struct ByteRangeTests {
    @Test func parsesOneRange() {
        #expect(ByteRange.parse("bytes=0-1", size: 100) == .part(start: 0, end: 1))
        #expect(ByteRange.parse("bytes=10-", size: 100) == .part(start: 10, end: 99))
        #expect(ByteRange.parse("bytes=-10", size: 100) == .part(start: 90, end: 99))
        #expect(ByteRange.parse("bytes=-500", size: 100) == .part(start: 0, end: 99))
        #expect(ByteRange.parse("bytes=50-9999", size: 100) == .part(start: 50, end: 99))
        #expect(ByteRange.parse("Bytes=5-6", size: 100) == .part(start: 5, end: 6))
        for bad in ["bytes=100-", "bytes=5-1", "items=0-1", "bytes=0-1,4-5", "bytes=-0", "bytes=x-y", "bytes=-", "bytes=", "0-1",
            "bytes=1-2-3", "bytes=99999999999999999999-", "bytes = 5-6"]
        {
            #expect(ByteRange.parse(bad, size: 100) == .unsatisfiable, "\(bad)")
        }
        #expect(ByteRange.parse("bytes=0-", size: 0) == .unsatisfiable)
        #expect(ByteRange.normalized(" bytes=0-1 ") == "bytes=0-1" && ByteRange.normalized("bytes=-5") == "bytes=-5")
        #expect(ByteRange.normalized("bytes=0-1,2-3") == nil && ByteRange.normalized("bytes=0-1\r\nX: y") == nil)
    }
}

// MARK: The server

/// A running review over `Day` with a stub Immich: the day search, a thumbnail of A5, and the
/// videos CV1 and VX (5 MB) that answer ranges. Every Immich answer echoes the API key in a
/// header the page must never see.
private struct LiveMedia {
    static let key = "test-key-7f3a"
    let root = tempFolder("oj-media-export")
    let out = tempFolder("oj-media-out")
    let server: ReviewServer
    let url: URL
    let port: UInt16
    let host: String
    let movie: Data
    let immichVideo: Data
    let session = URLSession(configuration: .ephemeral)

    init(withKey: Bool = true, decisions: DecisionsFile = DecisionsFile(matches: "sha")) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        for id in ["P1", "N1"] {
            try TestPictures.jpeg(seed: 0, width: 400, height: 300).write(to: root.appendingPathComponent("Resources/\(id).jpg"))
        }
        // Not a real movie: the server sends the bytes as they are.
        movie = Data((0..<(1_200_000)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        try movie.write(to: root.appendingPathComponent("Resources/V1.mov"))
        let video = Data((0..<(5 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 1) })
        immichVideo = video
        let search = try JSONSerialization.data(
            withJSONObject: ["assets": ["items": Day.immich(), "nextCursor": NSNull()]])
        let thumb = TestPictures.jpeg(seed: 1, width: 300, height: 225)
        let (host, stubSession) = StubURLProtocol.install { request in
            let path = request.url?.path ?? ""
            let echo = ["X-Echo": request.value(forHTTPHeaderField: "x-api-key") ?? "", "Set-Cookie": "s=1"]
            if path.hasSuffix("/search/metadata") { return StubReply(status: 200, body: search) }
            if path == "/api/assets/A5/thumbnail" { return StubReply(status: 200, body: thumb) }
            guard path.hasSuffix("/video/playback") else { return StubReply(status: 404) }
            guard ["/api/assets/CV1/video/playback", "/api/assets/VX/video/playback"].contains(path) else {
                return StubReply(status: 404, body: Data("no".utf8), headers: echo)
            }
            let size = Int64(video.count)
            var headers = echo.merging(["Content-Type": "video/mp4", "Accept-Ranges": "bytes"]) { $1 }
            guard let range = request.value(forHTTPHeaderField: "Range") else {
                headers["Content-Length"] = "\(size)"
                return StubReply(status: 200, body: video, headers: headers)
            }
            guard case .part(let a, let b) = ByteRange.parse(range, size: size) else {
                // As Immich answers a range past the end.
                headers["Content-Range"] = "bytes */\(size)"
                return StubReply(status: 404, headers: headers)
            }
            headers["Content-Range"] = "bytes \(a)-\(b)/\(size)"
            headers["Content-Length"] = "\(b - a + 1)"
            return StubReply(status: 206, body: video.subdata(in: Int(a)..<Int(b + 1)), headers: headers)
        }
        self.host = host
        let client = withKey
            ? ImmichClient(baseURL: URL(string: "https://\(host)")!, apiKey: Self.key, session: stubSession) : nil
        let pictures = ReviewPictures(exportRoot: root, out: out, client: client, session: stubSession)
        server = try ReviewServer(state: Day.state(decisions: decisions), out: out, pictures: pictures)
        url = try await server.start()
        port = UInt16(url.port!)
    }

    var immichRequests: [URLRequest] { StubURLProtocol.requests(host) }

    func get(_ path: String, range: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var r = URLRequest(url: URL(string: path, relativeTo: url)!)
        if let range { r.setValue(range, forHTTPHeaderField: "Range") }
        let (data, response) = try await session.data(for: r)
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

    func json(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func state() async throws -> [[String: Any]] {
        let (data, _) = try await get("api/state")
        return try #require(try json(data)["items"] as? [[String: Any]])
    }

    /// Sends `text` over a new TCP connection and returns everything the server sends back: up to
    /// the end of the answer, or what came before the connection failed, waited or was cancelled
    /// (at the latest after 30 s).
    func raw(_ text: String) async -> String {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let queue = DispatchQueue(label: "raw-media-client")
        let received = Bytes()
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
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, done, error in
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

private final class Bytes: @unchecked Sendable {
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

@Suite(.serialized, .timeLimit(.minutes(2))) struct ReviewMediaServerTests {
    @Test func theJournalVideoAnswersRanges() async throws {
        let live = try await LiveMedia()
        defer { live.server.stop() }
        let items = try await live.state()
        #expect(items[1]["video"] as? Bool == true && items[1]["candidateTypes"] as? [String] == ["VIDEO"])
        #expect(items[0]["candidateTypes"] as? [String] == ["IMAGE", "IMAGE"])
        let n = try #require(items[1]["journal"] as? Int)
        let size = live.movie.count
        // The whole file, in several pieces.
        let (whole, r) = try await live.get("vid/j/\(n)")
        #expect(r.statusCode == 200 && whole == live.movie)
        #expect(r.value(forHTTPHeaderField: "Content-Type") == "video/quicktime")
        #expect(r.value(forHTTPHeaderField: "Accept-Ranges") == "bytes")
        #expect(r.value(forHTTPHeaderField: "Content-Length") == "\(size)")
        #expect(r.value(forHTTPHeaderField: "Content-Security-Policy") == HTTPResponse.policy)
        #expect(r.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        // The first bytes (what a browser asks first), a middle range, the end.
        for (range, from, to) in [
            ("bytes=0-1", 0, 1), ("bytes=300000-700000", 300_000, 700_000), ("bytes=-10", size - 10, size - 1),
            ("bytes=\(size - 5)-", size - 5, size - 1), ("bytes=1000-99999999", 1000, size - 1),
        ] {
            let (part, p) = try await live.get("vid/j/\(n)", range: range)
            #expect(p.statusCode == 206, "\(range)")
            #expect(p.value(forHTTPHeaderField: "Content-Range") == "bytes \(from)-\(to)/\(size)", "\(range)")
            #expect(p.value(forHTTPHeaderField: "Content-Length") == "\(to - from + 1)", "\(range)")
            #expect(part == live.movie.subdata(in: from..<(to + 1)), "\(range)")
        }
        // A range outside the file, backwards, of another unit, or several: 416 with the size.
        for range in ["bytes=\(size)-", "bytes=5-1", "items=0-1", "bytes=0-1,5-6", "bytes=-0"] {
            let (_, bad) = try await live.get("vid/j/\(n)", range: range)
            #expect(bad.statusCode == 416, "\(range)")
            #expect(bad.value(forHTTPHeaderField: "Content-Range") == "bytes */\(size)", "\(range)")
        }
        let host = "Host: 127.0.0.1:\(live.port)\r\n"
        let two = await live.raw("GET /\(live.server.token)/vid/j/\(n) HTTP/1.1\r\n\(host)Range: bytes=0-1\r\nRange: bytes=2-3\r\n\r\n")
        #expect(two.hasPrefix("HTTP/1.1 416"))
    }

    @Test func onlyTheVideosOfTheItemsPlay() async throws {
        let live = try await LiveMedia()
        defer { live.server.stop() }
        let items = try await live.state()
        let photo = try #require(items[0]["journal"] as? Int)
        let images = try #require(items[0]["candidates"] as? [Int])
        // A journal photo is no video; an image candidate is not played; unknown numbers, kinds and
        // shapes are nothing.
        var paths = ["vid/j/\(photo)", "vid/j/99", "vid/j/-1", "vid/j/01", "vid/x/0", "vid/j/", "vid/j/0/x", "vid/i/99"]
        paths += images.map { "vid/i/\($0)" }
        for path in paths {
            let (_, r) = try await live.get(path)
            #expect(r.statusCode == 404, "\(path)")
        }
        let (_, post) = try await live.post("vid/j/\(photo)", "{}")
        #expect(post.statusCode == 405)
        let token = live.server.token
        for path in ["/\(token)/vid/j/../../matches.json", "/\(token)/vid/../img/j/0", "/\(token)/vid/j/%30"] {
            let answer = await live.raw("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(live.port)\r\n\r\n")
            #expect(answer.hasPrefix("HTTP/1.1 404"), "\(path)")
        }
        // No request for an image candidate's video went to Immich.
        #expect(!live.immichRequests.contains { $0.url?.path.hasSuffix("/video/playback") == true })
    }

    @Test func anImmichVideoIsPassedOnWithoutTheKey() async throws {
        let live = try await LiveMedia()
        defer { live.server.stop() }
        let items = try await live.state()
        let n = try #require((items[1]["candidates"] as? [Int])?.first)
        // The range goes to Immich with the key; the part comes back as Immich sent it.
        let (part, r) = try await live.get("vid/i/\(n)", range: "bytes=100-199")
        #expect(r.statusCode == 206 && part == live.immichVideo.subdata(in: 100..<200))
        #expect(r.value(forHTTPHeaderField: "Content-Range") == "bytes 100-199/\(live.immichVideo.count)")
        #expect(r.value(forHTTPHeaderField: "Content-Type") == "video/mp4")
        #expect(r.value(forHTTPHeaderField: "Content-Length") == "100")
        let sent = try #require(live.immichRequests.last { $0.url?.path == "/api/assets/CV1/video/playback" })
        #expect(sent.value(forHTTPHeaderField: "Range") == "bytes=100-199")
        #expect(sent.value(forHTTPHeaderField: "x-api-key") == LiveMedia.key)
        // The whole video (more than the 4 MB that may wait in memory) arrives whole.
        let (whole, w) = try await live.get("vid/i/\(n)")
        #expect(w.statusCode == 200 && whole == live.immichVideo)
        #expect(live.immichRequests.last?.value(forHTTPHeaderField: "Range") == nil)
        // Nothing of the key, and no other Immich header, reaches the page.
        let token = live.server.token
        let host = "Host: 127.0.0.1:\(live.port)\r\n"
        for range in ["Range: bytes=0-9\r\n", "Range: bytes=99999999-\r\n", ""] {
            let answer = await live.raw("GET /\(token)/vid/i/\(n) HTTP/1.1\r\n\(host)\(range)\r\n")
            #expect(!answer.contains(LiveMedia.key) && !answer.lowercased().contains("x-echo"), "\(range)")
            #expect(!answer.lowercased().contains("set-cookie"), "\(range)")
        }
        let refused = await live.raw("GET /\(token)/vid/i/\(n) HTTP/1.1\r\n\(host)Range: bytes=99999999-\r\n\r\n")
        #expect(refused.hasPrefix("HTTP/1.1 416") && refused.contains("Content-Range: bytes */\(live.immichVideo.count)\r\n"))
        // A range that is not one byte range never reaches Immich.
        let before = live.immichRequests.count
        let (_, bad) = try await live.get("vid/i/\(n)", range: "bytes=0-1,4-5")
        #expect(bad.statusCode == 416 && live.immichRequests.count == before)
    }

    @Test func theProxyNeverFollowsARedirect() async throws {
        // Immich answers the playback with a redirect to another host.
        let other = "elsewhere-\(UUID().uuidString.lowercased()).test"
        let target = URL(string: "https://\(other)/api/assets/CV1/video/playback")!
        let (host, session) = StubURLProtocol.install { _ in StubReply(status: 302, redirect: target) }
        let client = ImmichClient(baseURL: URL(string: "https://\(host)")!, apiKey: LiveMedia.key, session: session)
        let reply = await ReviewVideos.immich(id: "CV1", client: client, session: session, ranges: ["bytes=0-1"])
        guard case .whole(let response) = reply else {
            Issue.record("a redirect was passed on as a video")
            return
        }
        #expect(response.status == 502)
        #expect(!String(decoding: response.data, as: UTF8.self).contains(LiveMedia.key))
        // The key went to Immich once, and nothing went to the other host.
        let sent = StubURLProtocol.requests(host)
        #expect(sent.count == 1 && sent[0].value(forHTTPHeaderField: "x-api-key") == LiveMedia.key)
        #expect(StubURLProtocol.requests(other).isEmpty)
        // The stub's redirect is real: a load without the proxy's guard follows it with the key.
        _ = try? await session.data(for: client.playbackRequest(id: "CV1"))
        let followed = StubURLProtocol.requests(other)
        #expect(followed.count == 1 && followed.first?.value(forHTTPHeaderField: "x-api-key") == LiveMedia.key)
    }

    @Test func withoutAKeyNoImmichVideoAndNoSearch() async throws {
        let live = try await LiveMedia(withKey: false)
        defer { live.server.stop() }
        let (data, _) = try await live.get("api/state")
        #expect(try live.json(data)["search"] as? Bool == false)
        let items = try await live.state()
        let n = try #require((items[1]["candidates"] as? [Int])?.first)
        let (_, video) = try await live.get("vid/i/\(n)")
        #expect(video.statusCode == 503)
        let (_, more) = try await live.post("api/more", #"{"item": 0}"#)
        #expect(more.statusCode == 503)
        // The journal video needs no key.
        let (_, journal) = try await live.get("vid/j/\(try #require(items[1]["journal"] as? Int))", range: "bytes=0-1")
        #expect(journal.statusCode == 206)
    }

    @Test func showMoreOffersAssetsAndOnlyThoseCanBePicked() async throws {
        let live = try await LiveMedia()
        defer { live.server.stop() }
        let (stateData, _) = try await live.get("api/state")
        #expect(try live.json(stateData)["search"] as? Bool == true)
        let (data, r) = try await live.post("api/more", #"{"item": 0, "offset": 0}"#)
        #expect(r.statusCode == 200)
        let page = try live.json(data)
        let found = try #require(page["candidates"] as? [[String: Any]])
        #expect(found.map { $0["id"] as? String } == ["A5", "A12", "LP", "A2h"])
        #expect(found[1]["label"] as? String == "12 min earlier" && found[0]["video"] as? Bool == false)
        #expect(page["title"] as? String == "Within 3 hours" && page["more"] as? Bool == true)
        // The extra pictures are served by number; the next number is still nothing.
        let a5 = try #require(found[0]["n"] as? Int)
        let (picture, p) = try await live.get("img/i/\(a5)")
        #expect(p.statusCode == 200 && !picture.isEmpty)
        let (_, none) = try await live.get("img/i/\(a5 + 4)")
        #expect(none.statusCode == 404)
        // Bad questions.
        for body in ["{}", #"{"item": 9}"#, #"{"item": 0, "offset": -1}"#, #"{"item": 0, "offset": 99}"#, "nope"] {
            let (_, bad) = try await live.post("api/more", body)
            #expect(bad.statusCode == 400, "\(body)")
        }
        #expect(live.decisions == nil)

        // Only an id offered for this item may be picked.
        for body in [
            #"{"item": 0, "choice": "x", "immichAssetId": "A4h"}"#,  // not shown yet
            #"{"item": 0, "choice": "x", "immichAssetId": "AFar"}"#,  // never offered
            #"{"item": 1, "choice": "x", "immichAssetId": "A5"}"#,  // offered for another item
            #"{"item": 0, "choice": "x"}"#,
            #"{"item": 0, "choice": "x", "immichAssetId": ""}"#,
        ] {
            let (_, bad) = try await live.post("api/decide", body)
            #expect(bad.statusCode == 400, "\(body)")
        }
        #expect(live.decisions == nil)
        let (picked, ok) = try await live.post("api/decide", #"{"item": 0, "choice": "x", "immichAssetId": "A12"}"#)
        #expect(ok.statusCode == 200)
        #expect(try live.json(picked)["choice"] as? String == "x")
        let saved = try DecisionStore.load(out: live.out, matches: "sha").decisions
        #expect(saved.media == [
            MediaDecision(kind: .review, entryFile: Day.walk, assetId: "P1", immichAssetId: "A12", picked: "search"),
        ])
        #expect((try await live.state())[0]["choice"] as? String == "x")
        // The pick is marked when its page is shown again; the next page is the wider search.
        let (again, _) = try await live.post("api/more", #"{"item": 0, "offset": 0}"#)
        let marked = try #require(try live.json(again)["candidates"] as? [[String: Any]])
        #expect(marked.filter { $0["picked"] as? Bool == true }.map { $0["id"] as? String } == ["A12"])
        let (wide, _) = try await live.post("api/more", #"{"item": 0, "offset": 4}"#)
        let wider = try live.json(wide)
        #expect((wider["candidates"] as? [[String: Any]])?.map { $0["id"] as? String } == ["A4h", "A20h"])
        #expect(wider["more"] as? Bool == false)

        // A video item gets videos, and an extra video plays through the server.
        let (videoData, _) = try await live.post("api/more", #"{"item": 1}"#)
        let videos = try #require(try live.json(videoData)["candidates"] as? [[String: Any]])
        #expect(videos.map { $0["id"] as? String } == ["VX"] && videos[0]["video"] as? Bool == true)
        let (clip, c) = try await live.get("vid/i/\(try #require(videos[0]["n"] as? Int))", range: "bytes=0-1")
        #expect(c.statusCode == 206 && clip == live.immichVideo.prefix(2))
        #expect(live.immichRequests.contains { $0.url?.path == "/api/assets/VX/video/playback" })
    }

    @Test func aSavedSearchPickNeedsShowMoreAgainAfterARestart() async throws {
        // decisions.json from an earlier review: the pick counts as answered, and the server
        // takes the same pick again only after it offers it again.
        let earlier = DecisionsFile(matches: "sha", media: [
            MediaDecision(kind: .review, entryFile: Day.walk, assetId: "P1", immichAssetId: "A5", picked: "search"),
        ])
        let live = try await LiveMedia(decisions: earlier)
        defer { live.server.stop() }
        let (data, _) = try await live.get("api/state")
        let state = try live.json(data)
        #expect((state["items"] as? [[String: Any]])?[0]["choice"] as? String == "x")
        #expect((state["counts"] as? [String: Int])?["photosLeft"] == 2)
        let body = #"{"item": 0, "choice": "x", "immichAssetId": "A5"}"#
        let (_, refused) = try await live.post("api/decide", body)
        #expect(refused.statusCode == 400)
        let (more, _) = try await live.post("api/more", #"{"item": 0}"#)
        let found = try #require(try live.json(more)["candidates"] as? [[String: Any]])
        #expect(found.first { $0["id"] as? String == "A5" }?["picked"] as? Bool == true)
        let (_, taken) = try await live.post("api/decide", body)
        #expect(taken.statusCode == 200)
    }
}
