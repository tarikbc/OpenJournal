import Foundation
import OpenJournalCore
import Synchronization

/// A route's answer: a whole response, or a head and then a body sent piece by piece (a
/// video), so a large file never sits in memory at once.
enum Reply: Sendable {
    case whole(HTTPResponse)
    /// `length` is the body's size for `Content-Length`; nil when it is not known (the body then
    /// ends when the connection closes).
    case stream(HTTPResponse, length: Int64?, body: any BodySource)
}

/// The pieces of a body that is sent after its head.
protocol BodySource: Sendable {
    /// The next piece, or nil at the end. Throws when the body cannot be read to its end.
    func next() async throws -> Data?
    /// Ends the body (finished, failed, or the page went away). Called once, when sending ends.
    func close()
}

/// A part of a file on disk, read 256 KB at a time.
final class FileBody: BodySource {
    static let piece = 256 * 1024

    private struct State {
        var handle: FileHandle?
        var left: Int64
    }
    private let state: Mutex<State>

    /// `length` bytes from `start`. The handle is closed by `close()`.
    init(handle: FileHandle, start: Int64, length: Int64) throws {
        try handle.seek(toOffset: UInt64(start))
        state = Mutex(State(handle: handle, left: length))
    }

    func next() async throws -> Data? {
        try state.withLock { s in
            guard let handle = s.handle, s.left > 0 else { return nil }
            let data = try handle.read(upToCount: Int(min(s.left, Int64(Self.piece)))) ?? Data()
            // The file got shorter while it was sent: the body cannot be finished.
            guard !data.isEmpty else { throw CocoaError(.fileReadUnknown) }
            s.left -= Int64(data.count)
            return data
        }
    }

    func close() {
        let handle = state.withLock { s in
            defer { s.handle = nil }
            return s.handle
        }
        try? handle?.close()
    }
}

/// One Immich response, passed on to the page piece by piece. Reading from Immich pauses
/// while more than `high` bytes wait to be sent, so a whole video is never held in memory.
/// A redirect is never followed: the API key stays on the address it was meant for.
final class ImmichStream: NSObject, URLSessionDataDelegate, BodySource {
    static let high = 4 << 20

    private struct State {
        var task: URLSessionDataTask?
        var head: CheckedContinuation<HTTPURLResponse?, Never>?
        var reader: CheckedContinuation<Data?, Error>?
        var pieces: [Data] = []
        var buffered = 0
        var paused = false
        var finished = false
        var closed = false
        var failure: Error?
    }
    private let state = Mutex(State())

    /// Sends `request` and returns the response head, or nil when Immich could not be reached.
    func start(_ request: URLRequest, session: URLSession) async -> HTTPURLResponse? {
        let task = session.dataTask(with: request)
        task.delegate = self
        return await withCheckedContinuation { (c: CheckedContinuation<HTTPURLResponse?, Never>) in
            state.withLock { s in
                s.task = task
                s.head = c
            }
            task.resume()
        }
    }

    func next() async throws -> Data? {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data?, Error>) in
            enum Step { case give(Data), end, fail(Error), wait }
            let (step, wake): (Step, URLSessionDataTask?) = state.withLock { s in
                // Reading starts again once everything waiting is taken.
                let wake = s.paused ? s.task : nil
                s.paused = false
                if !s.pieces.isEmpty {
                    let data = s.pieces.reduce(into: Data()) { $0.append($1) }
                    s.pieces.removeAll()
                    s.buffered = 0
                    return (.give(data), wake)
                }
                if s.finished || s.closed { return (s.failure.map { .fail($0) } ?? .end, nil) }
                s.reader = c
                return (.wait, wake)
            }
            wake?.resume()
            switch step {
            case .give(let data): c.resume(returning: data)
            case .end: c.resume(returning: nil)
            case .fail(let error): c.resume(throwing: error)
            case .wait: break
            }
        }
    }

    func close() {
        let (task, reader, head) = state.withLock { s in
            s.closed = true
            s.pieces.removeAll()
            s.buffered = 0
            defer {
                s.task = nil
                s.reader = nil
                s.head = nil
            }
            return (s.task, s.reader, s.head)
        }
        task?.cancel()
        reader?.resume(returning: nil)
        head?.resume(returning: nil)
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
    ) async -> URLSession.ResponseDisposition {
        let head = state.withLock { s in
            defer { s.head = nil }
            return s.head
        }
        head?.resume(returning: response as? HTTPURLResponse)
        return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let (reader, pause) = state.withLock { s -> (CheckedContinuation<Data?, Error>?, Bool) in
            if s.closed { return (nil, false) }
            if let r = s.reader {
                s.reader = nil
                return (r, false)
            }
            s.pieces.append(data)
            s.buffered += data.count
            guard s.buffered > Self.high, !s.paused else { return (nil, false) }
            s.paused = true
            return (nil, true)
        }
        reader?.resume(returning: data)
        if pause { dataTask.suspend() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (head, reader, failure) = state.withLock { s in
            s.finished = true
            if !s.closed { s.failure = error }
            defer {
                s.task = nil
                s.head = nil
                s.reader = nil
            }
            return (s.head, s.reader, s.failure)
        }
        head?.resume(returning: nil)
        if let reader {
            if let failure { reader.resume(throwing: failure) } else { reader.resume(returning: nil) }
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// The videos of the review page: a journal video from the export folder, and an Immich
/// candidate's video through this server (the page never sees the API key). Both answer
/// `Range` requests, which browsers send to play and seek a video.
enum ReviewVideos {
    /// The content type of an export video file, by its extension; nil for anything else.
    static func type(ofFile file: String) -> String? {
        switch (file as NSString).pathExtension.lowercased() {
        case "mov": return "video/quicktime"
        case "mp4", "m4v": return "video/mp4"
        default: return nil
        }
    }

    /// `file` (relative to the export root), the bytes `ranges` (the `Range` headers) ask for.
    static func journal(root: URL, file: String, ranges: [String]) -> Reply {
        guard let type = type(ofFile: file),
            let handle = try? FileHandle(forReadingFrom: root.appendingPathComponent(file))
        else { return .whole(.text(404)) }
        guard let end = try? handle.seekToEnd() else {
            try? handle.close()
            return .whole(.text(404))
        }
        let size = Int64(end)
        var head = HTTPResponse(status: 200, contentType: type, headers: [("Accept-Ranges", "bytes")])
        var start: Int64 = 0
        var length = size
        if !ranges.isEmpty {
            let range = ranges.count == 1 ? ByteRange.parse(ranges[0], size: size) : .unsatisfiable
            switch range {
            case .unsatisfiable:
                try? handle.close()
                return .whole(refused(size: size))
            case .part(let a, let b):
                head.status = 206
                head.headers.append(("Content-Range", "bytes \(a)-\(b)/\(size)"))
                start = a
                length = b - a + 1
            }
        }
        guard let body = try? FileBody(handle: handle, start: start, length: length) else {
            try? handle.close()
            return .whole(.text(404))
        }
        return .stream(head, length: length, body: body)
    }

    /// 416, with the size when it is known.
    static func refused(size: Int64?, contentRange: String? = nil) -> HTTPResponse {
        var r = HTTPResponse.text(416)
        r.headers = [("Accept-Ranges", "bytes")]
        if let size { r.headers.append(("Content-Range", "bytes */\(size)")) }
        if let contentRange { r.headers.append(("Content-Range", contentRange)) }
        return r
    }

    /// Immich's `GET /api/assets/<id>/video/playback`, with the API key, passed on as it comes:
    /// status 200 or 206, `Content-Type`, `Content-Length`, `Content-Range` and `Accept-Ranges`.
    /// The page's `Range` goes to Immich. Nothing else of Immich's answer reaches the page: no
    /// other header, and for an error only this server's own short text.
    static func immich(id: String, client: ImmichClient?, session: URLSession, ranges: [String]) async -> Reply {
        guard let client else { return .whole(.text(503, "Videos from Immich need IMMICH_API_KEY.")) }
        // Only plain ids (UUIDs) reach Immich.
        guard VisionComparer.fileName(id) == id else { return .whole(.text(404)) }
        var request = client.playbackRequest(id: id)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if !ranges.isEmpty {
            guard ranges.count == 1, let range = ByteRange.normalized(ranges[0]) else {
                return .whole(refused(size: nil))
            }
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        let stream = ImmichStream()
        guard let upstream = await stream.start(request, session: session) else {
            stream.close()
            return .whole(.text(502, "Immich did not answer."))
        }
        func header(_ name: String) -> String? {
            guard let v = upstream.value(forHTTPHeaderField: name), v.count <= 200,
                v.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 0x20 && $0.value < 0x7F })
            else { return nil }
            return v.trimmingCharacters(in: .whitespaces)
        }
        let contentRange = header("Content-Range").flatMap { v in
            v.range(of: #"^bytes (\d{1,18}-\d{1,18}|\*)/(\d{1,18}|\*)$"#, options: .regularExpression) == nil ? nil : v
        }
        switch upstream.statusCode {
        case 200, 206:
            let type = header("Content-Type").flatMap { v -> String? in
                let main = v.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
                let parts = main.split(separator: "/")
                let plain = parts.count == 2 && main.allSatisfy { $0.isLetter || $0.isNumber || "/.+-".contains($0) }
                return plain && (parts[0] == "video" || main == "application/octet-stream") ? main : nil
            }
            var head = HTTPResponse(status: upstream.statusCode, contentType: type ?? "application/octet-stream")
            if header("Accept-Ranges")?.lowercased() == "bytes" { head.headers.append(("Accept-Ranges", "bytes")) }
            if upstream.statusCode == 206 {
                guard let contentRange else {
                    stream.close()
                    return .whole(.text(502, "Immich sent a part without its range."))
                }
                head.headers.append(("Content-Range", contentRange))
            }
            // A body URLSession decoded no longer has the length Immich gave.
            let encoded = header("Content-Encoding").map { $0.lowercased() != "identity" } ?? false
            let length = encoded ? nil : header("Content-Length").flatMap { Int64($0) }.flatMap { $0 >= 0 ? $0 : nil }
            return .stream(head, length: length, body: stream)
        case 400, 404, 416:
            stream.close()
            // Immich answers a range past the end with 404 and `Content-Range: bytes */<size>`.
            if let contentRange, contentRange.hasPrefix("bytes */") {
                return .whole(refused(size: nil, contentRange: contentRange))
            }
            return .whole(upstream.statusCode == 416 ? refused(size: nil) : .text(404))
        case 401, 403:
            stream.close()
            return .whole(.text(502, "Immich refused the key."))
        default:
            stream.close()
            return .whole(.text(502, "Immich did not send the video."))
        }
    }
}
