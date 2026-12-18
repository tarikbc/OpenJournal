import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import OpenJournalCore
import UniformTypeIdentifiers

// MARK: Immich stub

/// A canned HTTP answer.
struct StubReply: Sendable {
    var status: Int
    var body: Data = Data()
    /// Fail with this transport error instead of answering.
    var error: URLError.Code?
    /// Answer after this many seconds.
    var delay: TimeInterval = 0
    /// More response headers (they replace the default `Content-Type`).
    var headers: [String: String] = [:]
    /// Redirect to this URL with `status` (through the URL loading system, so the task's delegate
    /// is asked whether to follow it).
    var redirect: URL?

    static func json(_ text: String) -> StubReply { StubReply(status: 200, body: Data(text.utf8)) }
}

/// A URLProtocol stub keyed by host, so suites that run in parallel never share a handler.
/// No request leaves the process: every URL the session loads is answered here.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> StubReply

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var log: [String: [URLRequest]] = [:]

    /// A fresh host name and a session whose requests go to `handler`.
    static func install(_ handler: @escaping Handler) -> (host: String, session: URLSession) {
        let host = "immich-\(UUID().uuidString.lowercased()).test"
        lock.withLock {
            handlers[host] = handler
            log[host] = []
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return (host, URLSession(configuration: config))
    }

    static func requests(_ host: String) -> [URLRequest] {
        lock.withLock { log[host] ?? [] }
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
        if reply.delay > 0 { Thread.sleep(forTimeInterval: reply.delay) }
        if let code = reply.error {
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        }
        if let target = reply.redirect {
            let http = HTTPURLResponse(
                url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString])!
            var next = request
            next.url = target
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: http)
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let http = HTTPURLResponse(
            url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/octet-stream"].merging(reply.headers) { $1 })!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A fake Immich: day search answers with `assets`, thumbnails come from `thumbnails` (404 if absent).
struct FakeImmich {
    let host: String
    let session: URLSession
    let client: ImmichClient

    init(assets: [[String: Any]], thumbnails: [String: Data]) {
        let search = try! JSONSerialization.data(
            withJSONObject: ["assets": ["items": assets, "nextCursor": NSNull()]])
        let thumbs = thumbnails
        let (host, session) = StubURLProtocol.install { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/search/metadata") { return StubReply(status: 200, body: search) }
            let parts = path.split(separator: "/")
            if parts.count >= 3, parts.last == "thumbnail" {
                let id = String(parts[parts.count - 2])
                if let data = thumbs[id] { return StubReply(status: 200, body: data) }
                return StubReply(status: 404)
            }
            return StubReply(status: 500)
        }
        self.host = host
        self.session = session
        client = ImmichClient(
            baseURL: URL(string: "https://\(host)")!, apiKey: "test-key", session: session)
    }

    var requests: [URLRequest] { StubURLProtocol.requests(host) }
    var thumbnailRequests: [URLRequest] {
        requests.filter { $0.url?.path.hasSuffix("/thumbnail") == true }
    }
    var searchRequests: [URLRequest] {
        requests.filter { $0.url?.path.hasSuffix("/search/metadata") == true }
    }

    /// JSON for one Immich asset as the search endpoint returns it.
    static func asset(
        _ id: String, at date: Date, localDay: String, type: String = "IMAGE", width: Int,
        height: Int
    ) -> [String: Any] {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let utc = f.string(from: date)
        return [
            "id": id, "type": type, "localDateTime": "\(localDay)T\(utc.dropFirst(11))",
            "fileCreatedAt": utc, "checksum": "x", "width": width, "height": height,
            "isTrashed": false,
        ]
    }
}

// MARK: Pictures

enum TestPictures {
    /// A scene drawn to scale, so two sizes of one `seed` look the same and seeds look different.
    static func image(seed: Int, width: Int, height: Int) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let w = CGFloat(width), h = CGFloat(height)
        if seed % 2 == 0 {
            ctx.setFillColor(red: 0.1, green: 0.3, blue: 0.8, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(red: 0.95, green: 0.8, blue: 0.1, alpha: 1)
            ctx.fillEllipse(in: CGRect(x: w * 0.55, y: h * 0.5, width: w * 0.3, height: w * 0.3))
            ctx.setFillColor(red: 0.1, green: 0.6, blue: 0.2, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h * 0.35))
        } else {
            ctx.setFillColor(red: 0.9, green: 0.9, blue: 0.85, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setStrokeColor(red: 0.6, green: 0.1, blue: 0.1, alpha: 1)
            ctx.setLineWidth(w * 0.03)
            for i in 0..<8 {
                let x = w * CGFloat(i) / 8
                ctx.move(to: CGPoint(x: x, y: 0))
                ctx.addLine(to: CGPoint(x: x + w * 0.3, y: h))
            }
            ctx.strokePath()
            ctx.setFillColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1)
            ctx.fill(CGRect(x: w * 0.1, y: h * 0.6, width: w * 0.25, height: h * 0.3))
        }
        return ctx.makeImage()!
    }

    static func jpeg(seed: Int, width: Int, height: Int) -> Data {
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image(seed: seed, width: width, height: height), nil)
        CGImageDestinationFinalize(dest)
        return data as Data
    }
}

extension TestPictures {
    /// A short H.264 movie whose every frame is the picture `seed`.
    static func writeVideo(_ url: URL, seed: Int, width: Int, height: Int, seconds: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width,
                AVVideoHeightKey: height,
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        let picture = image(seed: seed, width: width, height: height)
        for i in 0..<(seconds * 4) {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pb = buffer!
            CVPixelBufferLockBaseAddress(pb, [])
            let ctx = CGContext(
                data: CVPixelBufferGetBaseAddress(pb), width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
            CVPixelBufferUnlockBaseAddress(pb, [])
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            adaptor.append(pb, withPresentationTime: CMTime(value: Int64(i), timescale: 4))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(seconds), timescale: 1))
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}

func tempFolder(_ prefix: String) -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "\(prefix)-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
