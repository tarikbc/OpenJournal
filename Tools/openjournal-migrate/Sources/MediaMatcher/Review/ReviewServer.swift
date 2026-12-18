import Foundation
import Network
import Synchronization

/// The review state and its file: every choice is written to `decisions.json` before the page
/// hears it is saved.
actor ReviewBook {
    private(set) var state: ReviewState
    let out: URL

    init(state: ReviewState, out: URL) {
        self.state = state
        self.out = out
    }

    /// Records a choice and writes `decisions.json` atomically. When the write fails, the
    /// choice is not kept and the error is thrown.
    func decide(item: Int, choice: String, immichAssetId: String? = nil) throws -> ReviewState {
        var next = state
        try next.decide(item: item, choice: choice, immichAssetId: immichAssetId)
        try DecisionStore.save(next.decisions, out: out)
        state = next
        return next
    }
}

/// A small HTTP server for the review page, on 127.0.0.1 only, at a random port. Every
/// request passes `RequestGuard` (host, token, method, JSON and origin for POSTs). It serves
/// the page, the items, the pictures and videos, finds more Immich candidates, and takes the
/// choices; "Done" ends it.
public final class ReviewServer: Sendable {
    let book: ReviewBook
    let catalog: ReviewCatalog
    let pictures: ReviewPictures
    let offers: ReviewOffers
    /// Loads Immich videos for the page, apart from the pictures, so a long video never holds
    /// back a picture.
    let videoSession: URLSession
    public let token: String
    let queue = DispatchQueue(label: "openjournal-migrate.review")
    let listener: NWListener
    let port = Mutex<UInt16>(0)
    let ready = Mutex<CheckedContinuation<UInt16, Error>?>(nil)
    let doneStream: AsyncStream<Void>
    let doneContinuation: AsyncStream<Void>.Continuation
    /// Seconds a connection may take to send its whole request. Serving it (a picture from a
    /// slow Immich) has no such limit.
    let readTimeout: TimeInterval

    /// Set when a connection's request is read, so the read time limit no longer applies.
    final class Reading: Sendable {
        let done = Mutex(false)
    }

    /// `search` finds more candidates ("Show more from Immich"); nil uses the pictures' Immich
    /// client, when there is one. `videoSession` loads Immich videos; nil uses the pictures'.
    public init(
        state: ReviewState, out: URL, pictures: ReviewPictures, search: CandidateSource? = nil,
        videoSession: URLSession? = nil, token: String = RequestGuard.newToken(), readTimeout: TimeInterval = 30
    ) throws {
        self.readTimeout = readTimeout
        book = ReviewBook(state: state, out: out)
        catalog = ReviewCatalog(state: state)
        self.pictures = pictures
        offers = ReviewOffers(
            catalog: catalog, state: state,
            source: search ?? pictures.client.map { ImmichCandidateSource(client: $0) })
        self.videoSession = videoSession ?? pictures.session
        self.token = token
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = false
        listener = try NWListener(using: parameters)
        (doneStream, doneContinuation) = AsyncStream.makeStream(of: Void.self)
    }

    /// Seconds `start()` waits for the listener to be ready.
    static let startDeadline: TimeInterval = 10

    /// Starts listening and returns the page's address, `http://127.0.0.1:<port>/<token>/`. Throws
    /// when the listener fails, waits (for example the network is not usable), or is not ready
    /// within `startDeadline`.
    public func start() async throws -> URL {
        let port = try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            ready.withLock { $0 = c }
            listener.stateUpdateHandler = { [weak self] state in
                self?.listenerChanged(to: state)
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else {
                    connection.cancel()
                    return
                }
                let reading = Reading()
                connection.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + self.readTimeout) {
                    if !reading.done.withLock({ $0 }) { connection.cancel() }
                }
                Task { await self.serve(connection, reading) }
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + Self.startDeadline) { [weak self] in
                self?.startTimedOut()
            }
        }
        self.port.withLock { $0 = port }
        return URL(string: "http://127.0.0.1:\(port)/\(token)/")!
    }

    /// The listener's state while `start()` waits. `.waiting` ends the start with its error and
    /// cancels the listener, only while the start still waits: a `.waiting` during a review does
    /// not stop the page.
    func listenerChanged(to state: NWListener.State) {
        switch state {
        case .ready:
            let p = listener.port?.rawValue ?? 0
            ready.withLock { $0.take() }?.resume(returning: p)
        case .waiting(let error):
            if let c = ready.withLock({ $0.take() }) {
                c.resume(throwing: error)
                listener.cancel()
            }
        case .failed(let error):
            ready.withLock { $0.take() }?.resume(throwing: error)
        case .cancelled:
            ready.withLock { $0.take() }?.resume(throwing: CancellationError())
        default:
            break
        }
    }

    /// `startDeadline` passed: a start that still waits ends with `ETIMEDOUT`.
    func startTimedOut() {
        guard let c = ready.withLock({ $0.take() }) else { return }
        c.resume(throwing: NWError.posix(.ETIMEDOUT))
        listener.cancel()
    }

    /// Returns when the page's "Done" was pressed.
    public func finished() async {
        for await _ in doneStream { return }
    }

    /// The counts of the choices so far.
    public func counts() async -> ReviewCounts {
        await book.state.counts
    }

    public func stop() {
        listener.cancel()
        doneContinuation.finish()
    }

    // MARK: Connections

    private func serve(_ connection: NWConnection, _ reading: Reading) async {
        var buffer = Data()
        while true {
            guard let chunk = await receive(connection) else {
                connection.cancel()
                return
            }
            buffer.append(chunk)
            switch HTTPRequest.parse(buffer) {
            case .incomplete:
                continue
            case .invalid(let status):
                reading.done.withLock { $0 = true }
                await send(connection, .text(status))
                return
            case .complete(let request, _):
                reading.done.withLock { $0 = true }
                let guardian = RequestGuard(port: port.withLock { $0 }, token: token)
                switch guardian.check(request) {
                case .reject(let status):
                    await send(connection, .text(status))
                case .allow(let method, let path):
                    let (reply, finish) = await route(method: method, path: path, request: request)
                    switch reply {
                    case .whole(let response):
                        await send(connection, response)
                    case .stream(let head, let length, let body):
                        await stream(connection, head: head, length: length, body: body)
                    }
                    if finish { doneContinuation.yield() }
                }
                return
            }
        }
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                c.resume(returning: data.flatMap { $0.isEmpty ? nil : $0 })
            }
        }
    }

    private func send(_ connection: NWConnection, _ response: HTTPResponse) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            connection.send(
                content: response.data, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { _ in c.resume() })
        }
        connection.cancel()
    }

    /// Sends the head, then the body as it comes. Each piece waits until the connection took the
    /// one before, so a page that reads slowly (a paused video) slows the reading too. When the
    /// page goes away the body is closed (a file, or the Immich request) at once.
    private func stream(_ connection: NWConnection, head: HTTPResponse, length: Int64?, body: any BodySource) async {
        defer {
            body.close()
            connection.cancel()
        }
        guard await write(connection, head.head(length: length)) else { return }
        while let piece = try? await body.next() {
            guard await write(connection, piece) else { return }
        }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            connection.send(
                content: nil, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { _ in c.resume() })
        }
    }

    /// False when the connection failed (the page went away).
    private func write(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            connection.send(
                content: data, contentContext: .defaultStream, isComplete: false,
                completion: .contentProcessed { error in c.resume(returning: error == nil) })
        }
    }

    // MARK: Routes

    struct Choice: Decodable {
        let item: Int
        let choice: String
        /// With `x` only: an asset a "more" answer offered for the item.
        let immichAssetId: String?
    }

    struct More: Decodable {
        let item: Int
        /// How many extra candidates the page has already.
        let offset: Int?
    }

    /// The reply, and true when the review is finished. Videos (`vid/…`) are sent in pieces.
    func route(method: String, path: String, request: HTTPRequest) async -> (Reply, Bool) {
        if path.hasPrefix("/vid/") {
            return (await video(method: method, path: path, ranges: request.headers("range")), false)
        }
        let (response, finish) = await route(method: method, path: path, body: request.body)
        return (.whole(response), finish)
    }

    /// `vid/j/<n>`: the journal video of a photo item, from the export folder. `vid/i/<n>`: an
    /// Immich candidate the page was given that is a video, from Immich. Nothing else.
    func video(method: String, path: String, ranges: [String]) async -> Reply {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "vid", let n = Int(parts[3]), String(n) == parts[3]
        else { return .whole(.text(404)) }
        guard method == "GET" else { return .whole(.text(405)) }
        switch parts[2] {
        case "j" where catalog.journalVideos.contains(n) && catalog.journalFiles.indices.contains(n):
            return ReviewVideos.journal(root: pictures.exportRoot, file: catalog.journalFiles[n], ranges: ranges)
        case "i":
            guard let (id, isVideo) = await offers.asset(n), isVideo else { return .whole(.text(404)) }
            return await ReviewVideos.immich(id: id, client: pictures.client, session: videoSession, ranges: ranges)
        default:
            return .whole(.text(404))
        }
    }

    /// The response, and true when the review is finished.
    func route(method: String, path: String, body: Data) async -> (HTTPResponse, Bool) {
        func only(_ m: String, _ make: () async -> HTTPResponse) async -> (HTTPResponse, Bool) {
            method == m ? (await make(), false) : (.text(405), false)
        }
        switch path {
        case "":
            return (HTTPResponse(status: 302, location: "/\(token)/"), false)
        case "/":
            return await only("GET") { HTTPResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(ReviewPage.html.utf8)) }
        case "/app.css":
            return await only("GET") { HTTPResponse(status: 200, contentType: "text/css; charset=utf-8", body: Data(ReviewPage.css.utf8)) }
        case "/app.js":
            return await only("GET") { HTTPResponse(status: 200, contentType: "text/javascript; charset=utf-8", body: Data(ReviewPage.script.utf8)) }
        case "/api/state":
            return await only("GET") {
                guard let data = try? catalog.stateJSON(await book.state, search: offers.canSearch) else {
                    return .text(500)
                }
                return .json(data)
            }
        case "/api/more":
            return await only("POST") {
                guard let m = try? JSONDecoder().decode(More.self, from: body) else { return .text(400) }
                let pick = await book.state.searchPick(for: m.item)
                do throws(ReviewOffers.Failure) {
                    let page = try await offers.more(item: m.item, offset: m.offset ?? 0, pick: pick)
                    guard let data = try? JSONEncoder().encode(page) else { return .text(500) }
                    return .json(data)
                } catch {
                    switch error {
                    case .unknownItem, .badOffset: return .text(400)
                    case .unavailable: return .text(503, "Show more needs IMMICH_API_KEY.")
                    case .refused: return .text(502, "Immich refused the key.")
                    case .immich: return .text(502, "Immich did not answer.")
                    }
                }
            }
        case "/api/decide":
            return await only("POST") {
                guard let c = try? JSONDecoder().decode(Choice.self, from: body) else { return .text(400) }
                // An extra pick only for an asset this server offered for this item.
                if c.choice == "x" {
                    guard let id = c.immichAssetId, await offers.isOffered(item: c.item, id: id) else {
                        return .text(400)
                    }
                }
                do {
                    let state = try await book.decide(
                        item: c.item, choice: c.choice, immichAssetId: c.choice == "x" ? c.immichAssetId : nil)
                    return .json(Self.encode(["choice": state.choice(for: c.item) as Any, "counts": state.counts]))
                } catch is ReviewError {
                    return .text(400)
                } catch {
                    return .text(500, "Cannot write decisions.json.")
                }
            }
        case "/api/done":
            guard method == "POST" else { return (.text(405), false) }
            return (.json(Self.encode(["counts": await book.state.counts])), true)
        default:
            break
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "img", let n = Int(parts[3]), String(n) == parts[3]
        else { return (.text(404), false) }
        guard method == "GET" else { return (.text(405), false) }
        let picture: (Data, String)?
        switch parts[2] {
        case "j" where catalog.journalFiles.indices.contains(n):
            picture = await pictures.journal(file: catalog.journalFiles[n])
        case "i":
            guard let (id, _) = await offers.asset(n) else { return (.text(404), false) }
            picture = await pictures.immich(id: id)
        default:
            return (.text(404), false)
        }
        guard let (data, type) = picture else { return (.text(404), false) }
        return (HTTPResponse(status: 200, contentType: type, body: data), false)
    }

    private static func encode(_ object: [String: Any]) -> Data {
        var plain: [String: Any] = [:]
        for (k, v) in object {
            if let c = v as? ReviewCounts {
                plain[k] = ["dates": c.dates, "datesLeft": c.datesLeft, "photos": c.photos, "photosLeft": c.photosLeft]
            } else if let s = v as? String {
                plain[k] = s
            } else {
                plain[k] = NSNull()
            }
        }
        return (try? JSONSerialization.data(withJSONObject: plain, options: [.sortedKeys])) ?? Data("{}".utf8)
    }
}
