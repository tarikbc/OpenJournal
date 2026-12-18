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
    func decide(item: Int, choice: String) throws -> ReviewState {
        var next = state
        try next.decide(item: item, choice: choice)
        try DecisionStore.save(next.decisions, out: out)
        state = next
        return next
    }
}

/// A small HTTP server for the review page, on 127.0.0.1 only, at a random port. Every
/// request passes `RequestGuard` (host, token, method, JSON and origin for POSTs). It serves
/// the page, the items, the pictures, and takes the choices; "Done" ends it.
public final class ReviewServer: Sendable {
    let book: ReviewBook
    let catalog: ReviewCatalog
    let pictures: ReviewPictures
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

    public init(
        state: ReviewState, out: URL, pictures: ReviewPictures, token: String = RequestGuard.newToken(),
        readTimeout: TimeInterval = 30
    ) throws {
        self.readTimeout = readTimeout
        book = ReviewBook(state: state, out: out)
        catalog = ReviewCatalog(state: state)
        self.pictures = pictures
        self.token = token
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = false
        listener = try NWListener(using: parameters)
        (doneStream, doneContinuation) = AsyncStream.makeStream(of: Void.self)
    }

    /// Starts listening and returns the page's address, `http://127.0.0.1:<port>/<token>/`.
    public func start() async throws -> URL {
        let port = try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            ready.withLock { $0 = c }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let p = self.listener.port?.rawValue ?? 0
                    self.ready.withLock { $0.take() }?.resume(returning: p)
                case .failed(let error):
                    self.ready.withLock { $0.take() }?.resume(throwing: error)
                case .cancelled:
                    self.ready.withLock { $0.take() }?.resume(throwing: CancellationError())
                default:
                    break
                }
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
        }
        self.port.withLock { $0 = port }
        return URL(string: "http://127.0.0.1:\(port)/\(token)/")!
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
                    let (response, finish) = await route(method: method, path: path, body: request.body)
                    await send(connection, response)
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

    // MARK: Routes

    struct Choice: Decodable {
        let item: Int
        let choice: String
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
                guard let data = try? catalog.stateJSON(await book.state) else { return .text(500) }
                return .json(data)
            }
        case "/api/decide":
            return await only("POST") {
                guard let c = try? JSONDecoder().decode(Choice.self, from: body) else { return .text(400) }
                do {
                    let state = try await book.decide(item: c.item, choice: c.choice)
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
        case "i" where catalog.immichIds.indices.contains(n):
            picture = await pictures.immich(id: catalog.immichIds[n])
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
