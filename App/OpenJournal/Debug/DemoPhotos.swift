#if DEBUG
import Foundation
import OpenJournalCore
import UIKit

/// Fake photos for the `-uitest-memory` launch mode: a photo library with two photos not yet in Immich, an Immich
/// that answers from this process (`DemoImmich`), and fixed place names. Every picture is drawn here; nothing is read
/// from Photos and no request leaves the app. All on today's journal day (the `-uitest-now` clock's, when it is given).
enum DemoPhotos {
    /// "-uitest-now <seconds since 1970>": the launch's fixed wall clock; nil without it (the real clock).
    static let fixedNow: Date? = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "-uitest-now"), index + 1 < arguments.count,
            let seconds = TimeInterval(arguments[index + 1])
        else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }()

    /// Today's journal day at launch, at `hour`:`minute` local time. With `-uitest-now`, the journal day of that clock,
    /// so a UI test's photos are on its fixed day whatever the real day is.
    static func time(_ hour: Int, _ minute: Int, second: Int = 0) -> Date {
        let day = EntryDay.date(from: EntryDay.journalDay(for: fixedNow ?? Date())) ?? Date()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(bySettingHour: hour, minute: minute, second: second, of: day) ?? day
    }

    static let market = GeoPoint(latitude: -23.5617, longitude: -46.6917)
    static let square = GeoPoint(latitude: -23.5573, longitude: -46.6834)

    /// A picture in bands of colour, like a landscape.
    static func picture(_ colors: [UIColor], size: CGSize = CGSize(width: 360, height: 360)) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let stops = [0.0, 0.38, 0.6, 0.78, 1.0]
            for (index, color) in colors.prefix(4).enumerated() {
                color.setFill()
                let top = size.height * stops[index]
                let bottom = size.height * stops[min(index + 1, stops.count - 1)]
                let last = index == min(colors.count, 4) - 1
                context.fill(CGRect(x: 0, y: top, width: size.width, height: (last ? size.height : bottom) - top))
            }
        }
    }

    static func color(_ hex: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// The demo photo library: two photos taken today that Immich does not have.
struct DemoPhotoLibrary: PhotoLibrary {
    private struct Item {
        let asset: LibraryAsset
        let colors: [UInt32]
    }

    private let items: [Item] = [
        Item(
            asset: LibraryAsset(
                localIdentifier: "DEMO-1/L0/001", type: .photo, capturedAt: DemoPhotos.time(18, 20), modifiedAt: nil,
                pixelWidth: 3024, pixelHeight: 4032, duration: 0,
                location: GeoPoint(latitude: -23.5575, longitude: -46.6832)),
            colors: [0xF4C9A0, 0xE3A27C, 0xA65A4A, 0x6E3B33]),
        Item(
            asset: LibraryAsset(
                localIdentifier: "DEMO-2/L0/001", type: .photo, capturedAt: DemoPhotos.time(21, 5), modifiedAt: nil,
                pixelWidth: 4032, pixelHeight: 3024, duration: 0),
            colors: [0x1F2440, 0x2E3A55, 0xC99B5E, 0x3A3026]),
    ]

    func access() -> LibraryAccess { .full }
    func requestAccess() async -> LibraryAccess { .full }

    func assets(from start: Date, to end: Date) async -> [LibraryAsset] {
        items.map(\.asset).filter { $0.capturedAt >= start && $0.capturedAt < end }
    }

    func asset(localIdentifier: String) async -> LibraryAsset? {
        items.first { $0.asset.localIdentifier == localIdentifier }?.asset
    }

    func readOriginal(
        localIdentifier: String, allowsNetwork: Bool, receive: @escaping @Sendable (Data) -> Void
    ) async throws {
        guard items.contains(where: { $0.asset.localIdentifier == localIdentifier }) else {
            throw LibraryError.notFound
        }
        receive(Data("demo original \(localIdentifier)".utf8))
    }

    func image(localIdentifier: String, maxPixelSize: CGFloat) async -> UIImage? {
        guard let item = items.first(where: { $0.asset.localIdentifier == localIdentifier }) else { return nil }
        return DemoPhotos.picture(item.colors.map(DemoPhotos.color))
    }
}

/// An Immich that answers inside the app, for `https://immich.example.test`: the day search, the checksum search (no
/// match), thumbnails and asset lookups. Anything else is 404.
final class DemoImmich: URLProtocol, @unchecked Sendable {
    static let host = "immich.example.test"

    private struct Asset {
        let id: String
        let hour: Int
        let minute: Int
        let video: Int?
        let point: GeoPoint
        let colors: [UInt32]
    }

    private static let assets: [Asset] = [
        Asset(id: "6f1c2a50-0001-4a8e-9c1d-000000000001", hour: 8, minute: 42, video: nil, point: DemoPhotos.market,
              colors: [0xCFE3C8, 0xE9C46A, 0xD96C47, 0x7A9E7E]),
        Asset(id: "6f1c2a50-0002-4a8e-9c1d-000000000002", hour: 8, minute: 55, video: nil, point: DemoPhotos.market,
              colors: [0xF3D9B1, 0xE8C9A0, 0xB5835A, 0x8A5F3E]),
        Asset(id: "6f1c2a50-0003-4a8e-9c1d-000000000003", hour: 9, minute: 10, video: 24_000, point: DemoPhotos.market,
              colors: [0xE8E1D3, 0xC9B8A3, 0x9A6B4E, 0x6B4A36]),
        Asset(id: "6f1c2a50-0004-4a8e-9c1d-000000000004", hour: 9, minute: 31, video: nil, point: DemoPhotos.market,
              colors: [0xDDE7EE, 0xA9C1D1, 0x6F8FA6, 0x4C6A80]),
        Asset(id: "6f1c2a50-0005-4a8e-9c1d-000000000005", hour: 10, minute: 2, video: nil, point: DemoPhotos.market,
              colors: [0xF6E3B4, 0xEBC77E, 0xC9773A, 0x8F4F24]),
        Asset(id: "6f1c2a50-0006-4a8e-9c1d-000000000006", hour: 11, minute: 14, video: nil, point: DemoPhotos.market,
              colors: [0xD7E6D0, 0x9DBF94, 0x4E7A55, 0x2F5236]),
        Asset(id: "6f1c2a50-0007-4a8e-9c1d-000000000007", hour: 17, minute: 51, video: nil, point: DemoPhotos.square,
              colors: [0xF7D6A8, 0xF0B583, 0xE0895A, 0x9C5136]),
        Asset(id: "6f1c2a50-0008-4a8e-9c1d-000000000008", hour: 19, minute: 38, video: nil, point: DemoPhotos.square,
              colors: [0x2E3A55, 0x46506E, 0xC99B5E, 0x5A4632]),
    ]

    /// A session whose Immich requests this class answers.
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.protocolClasses = [DemoImmich.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, body) = Self.answer(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": status == 200 && body.first == 0xFF ? "image/jpeg" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func answer(_ request: URLRequest) -> (Int, Data) {
        let parts = (request.url?.path ?? "").split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "api" else { return (404, Data()) }
        // Settings' Immich check: an Immich 3.
        if parts[1...] == ["server", "version"] {
            return (200, Data(#"{"major":3,"minor":0,"patch":0}"#.utf8))
        }
        if parts[1] == "search", request.httpMethod == "POST" {
            return (200, search(body(of: request)))
        }
        guard parts[1] == "assets", parts.count >= 3, let asset = assets.first(where: { $0.id == parts[2] }) else {
            return (404, Data())
        }
        switch parts.dropFirst(3).joined(separator: "/") {
        case "thumbnail":
            let picture = DemoPhotos.picture(asset.colors.map(DemoPhotos.color))
            return (200, picture.jpegData(compressionQuality: 0.8) ?? Data())
        case "":
            return (200, (try? JSONSerialization.data(withJSONObject: json(asset))) ?? Data())
        default:
            return (404, Data())
        }
    }

    /// The day search answers the assets taken in its range; the checksum search finds nothing.
    private static func search(_ body: Data) -> Data {
        var items: [[String: Any]] = []
        let request = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let filter = request?["filter"] as? [String: Any]
        if let takenAt = filter?["takenAt"] as? [String: String], let from = parse(takenAt["gte"]),
            let to = parse(takenAt["lt"])
        {
            items = assets.filter { (from..<to).contains(DemoPhotos.time($0.hour, $0.minute)) }.map(json)
        }
        let page: [String: Any] = ["assets": ["items": items, "nextCursor": NSNull()]]
        return (try? JSONSerialization.data(withJSONObject: page)) ?? Data()
    }

    private static func json(_ asset: Asset) -> [String: Any] {
        let taken = DemoPhotos.time(asset.hour, asset.minute)
        let wall = DateFormatter()
        wall.locale = Locale(identifier: "en_US_POSIX")
        wall.timeZone = .current
        wall.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        let utc = ISO8601DateFormatter()
        utc.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [
            "id": asset.id, "type": asset.video == nil ? "IMAGE" : "VIDEO", "localDateTime": wall.string(from: taken),
            "fileCreatedAt": utc.string(from: taken), "checksum": Data(repeating: UInt8(asset.minute), count: 20)
                .base64EncodedString(),
            "width": 4032, "height": 3024, "duration": asset.video ?? 0, "isTrashed": false,
            "exifInfo": ["latitude": asset.point.latitude, "longitude": asset.point.longitude],
        ]
    }

    private static func parse(_ text: String?) -> Date? {
        guard let text else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    private static func body(of request: URLRequest) -> Data {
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
}

/// A demo place search: fixed places in Pinheiros whose name has the words typed. No request leaves the app.
struct DemoPlaceSearch: PlaceSearching {
    static let places = [
        Place(name: "Pinheiros market", address: "Pinheiros, São Paulo", latitude: -23.5617, longitude: -46.6917,
              source: .search),
        Place(name: "Praça Benedito Calixto", address: "Pinheiros, São Paulo", latitude: -23.5573,
              longitude: -46.6834, source: .search),
        Place(name: "Café Girondino", address: "Centro, São Paulo", latitude: -23.5450, longitude: -46.6340,
              source: .search),
    ]

    func places(matching query: String, near point: GeoPoint?) async throws -> [Place] {
        let words = PhotoPlaces.nameKey(query).split(separator: " ")
        return Self.places.filter { place in
            let name = PhotoPlaces.nameKey(place.name)
            return words.allSatisfy { name.contains($0) }
        }
    }
}

/// A demo location: access is given, and the iPhone is at the square.
@MainActor
final class DemoLocation: CurrentLocating {
    func access() -> LocationAccess { .allowed }
    func requestAccess() async -> LocationAccess { .allowed }
    func currentPoint() async throws -> GeoPoint { DemoPhotos.square }
}

/// Fixed names for the demo points.
struct DemoPlaceNaming: PlaceNaming {
    func placeName(for point: GeoPoint) async throws -> PlaceName? {
        if point.distance(to: DemoPhotos.market) < 500 {
            return PlaceName(name: "Pinheiros market", address: "Pinheiros, São Paulo")
        }
        if point.distance(to: DemoPhotos.square) < 500 {
            return PlaceName(name: "Praça Benedito Calixto", address: "Pinheiros, São Paulo")
        }
        return nil
    }
}
#endif
