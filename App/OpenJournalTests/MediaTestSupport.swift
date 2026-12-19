import AVFoundation
import Foundation
import OpenJournalCore
import UIKit
@testable import OpenJournal

enum TestPictures {
    /// A small PNG in one colour.
    static func png(width: Int = 8, height: Int = 6, color: UIColor = .systemTeal) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    static func image(width: Int = 8, height: Int = 6) -> UIImage {
        UIImage(data: png(width: width, height: height))!
    }
}

/// A fresh folder in the temporary directory. Remove it with `cleanUp()`.
struct TemporaryFolder {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("MediaTests-\(UUID().uuidString)", isDirectory: true)

    func cleanUp() { try? FileManager.default.removeItem(at: url) }

    var files: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
    }
}

/// A fake Immich on the URLProtocol stub: thumbnails and previews from `pictures`, asset lookups from `assets`, videos
/// from `videos`. Anything else is 404, as Immich answers for an unknown asset.
struct FakeImmichServer {
    let host: String
    let session: URLSession

    init(
        pictures: [String: Data] = [:], assets: Set<String> = [], trashed: Set<String> = [], videos: Set<String> = [],
        failure: URLError.Code? = nil, status: Int? = nil
    ) {
        host = StubURLProtocol.add { request in
            if let failure { return .failure(failure) }
            if let status { return StubReply(status: status) }
            let parts = (request.url?.path ?? "").split(separator: "/").map(String.init)
            // /api/assets/{id}[/thumbnail | /video/playback]
            guard parts.count >= 3, parts[0] == "api", parts[1] == "assets" else { return StubReply(status: 404) }
            let id = parts[2]
            switch parts.dropFirst(3).joined(separator: "/") {
            case "thumbnail":
                guard let data = pictures[id] else { return StubReply(status: 404) }
                return StubReply(status: 200, body: data)
            case "video/playback":
                return videos.contains(id) ? StubReply(status: 206, body: Data([0, 0])) : StubReply(status: 404)
            case "":
                guard assets.contains(id) || trashed.contains(id) else { return StubReply(status: 404) }
                return StubReply(status: 200, body: Self.assetJSON(id, trashed: trashed.contains(id)))
            default:
                return StubReply(status: 404)
            }
        }
        session = StubURLProtocol.session()
    }

    var url: URL { URL(string: "https://\(host)")! }
    var requests: [URLRequest] { StubURLProtocol.requests(host) }

    func media(store: ThumbnailStore, apiKey: String = "test-key") -> ImmichMedia {
        let selector = EndpointSelector(away: url, home: nil, probe: { _ in false })
        return ImmichMedia(selector: selector, apiKey: apiKey, store: store, session: session)
    }

    static func assetJSON(_ id: String, trashed: Bool) -> Data {
        let json: [String: Any] = [
            "id": id, "type": "IMAGE", "localDateTime": "2026-12-16T10:54:22.000Z",
            "fileCreatedAt": "2026-12-16T10:54:22.000Z", "checksum": "AAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            "isTrashed": trashed,
        ]
        return try! JSONSerialization.data(withJSONObject: json)
    }
}

/// A fake `MediaLoading` with set answers. It counts the lookups.
final class FakeMedia: MediaLoading, @unchecked Sendable {
    private let lock = NSLock()
    private var _picture: Result<UIImage, Error>
    private var _imageCalls = 0
    private let existence: Result<Bool, Error>
    private let memory: UIImage?
    private let disk: [ImmichMediaSize: UIImage]
    private let video: URL?
    private let videoFailure: (any Error)?
    let network: NetworkGeneration?
    private var _existsCalls = 0

    init(
        picture: Result<UIImage, Error>, existence: Result<Bool, Error> = .success(true), memory: UIImage? = nil,
        disk: [ImmichMediaSize: UIImage] = [:], video: URL? = nil, videoFailure: (any Error)? = nil,
        network: NetworkGeneration? = nil
    ) {
        _picture = picture
        self.existence = existence
        self.memory = memory
        self.disk = disk
        self.video = video
        self.videoFailure = videoFailure
        self.network = network
    }

    var existsCalls: Int { lock.withLock { _existsCalls } }
    var imageCalls: Int { lock.withLock { _imageCalls } }

    /// The answer to `image(id:size:)`: change it to bring Immich back.
    var picture: Result<UIImage, Error> {
        get { lock.withLock { _picture } }
        set { lock.withLock { _picture = newValue } }
    }

    func cachedImage(id: String, size: ImmichMediaSize) -> UIImage? { memory }
    func storedImage(id: String, size: ImmichMediaSize) async -> UIImage? { disk[size] }
    func image(id: String, size: ImmichMediaSize) async throws -> UIImage {
        lock.withLock { _imageCalls += 1 }
        return try picture.get()
    }

    func exists(id: String) async throws -> Bool {
        lock.withLock { _existsCalls += 1 }
        return try existence.get()
    }

    func playbackAsset(id: String) async throws -> AVURLAsset {
        if let videoFailure { throw videoFailure }
        guard let video else { throw URLError(.notConnectedToInternet) }
        return AVURLAsset(url: video)
    }
}

extension VideoModel {
    /// A player item status that never changes: tests whose players stream from hosts that do not exist (AVFoundation
    /// does not use the stub) never see their items fail.
    static let steady: (AVPlayerItem) -> AsyncStream<AVPlayerItem.Status> = { _ in
        AsyncStream { $0.yield(.unknown) }
    }
}

/// Polls `condition` on the main actor until it holds, for up to two seconds.
@MainActor func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<400 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// A switch the fakes read from any thread.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ value: Bool) { _value = value }
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// A fake photo library for pending links.
struct FakeLibrary: PendingPhotoLoading {
    let picture: UIImage?
    func image(for photo: PendingPhoto, size: ImmichMediaSize) async -> UIImage? { picture }
}

// MARK: Photo library and Immich search fakes (pending links)

/// A fake photo library with set assets and original bytes. It never touches Photos, and it records what it was asked.
final class FakePhotoLibrary: PhotoLibrary, @unchecked Sendable {
    struct Item {
        var asset: LibraryAsset
        /// The original resource in chunks; nil: the original cannot be read (for example only in iCloud).
        var original: [Data]?
    }

    private let lock = NSLock()
    private var _access: LibraryAccess
    private let granted: LibraryAccess
    private let items: [Item]
    private let picture: UIImage?
    private let beforeRead: (@Sendable () async -> Void)?
    private var _reads: [(id: String, allowsNetwork: Bool)] = []
    private var _listCalls = 0
    private var _imageSizes: [CGFloat] = []
    private var _accessRequests = 0

    /// `beforeRead` runs before each original is read (to hold hashing back).
    init(
        access: LibraryAccess = .full, granted: LibraryAccess = .full, items: [Item] = [], picture: UIImage? = nil,
        beforeRead: (@Sendable () async -> Void)? = nil
    ) {
        _access = access
        self.granted = granted
        self.items = items
        self.picture = picture
        self.beforeRead = beforeRead
    }

    var reads: [(id: String, allowsNetwork: Bool)] { lock.withLock { _reads } }
    var listCalls: Int { lock.withLock { _listCalls } }
    var imageSizes: [CGFloat] { lock.withLock { _imageSizes } }
    var accessRequests: Int { lock.withLock { _accessRequests } }

    func access() -> LibraryAccess { lock.withLock { _access } }

    func requestAccess() async -> LibraryAccess {
        lock.withLock {
            _accessRequests += 1
            if _access == .notDetermined { _access = granted }
            return _access
        }
    }

    func assets(from start: Date, to end: Date) async -> [LibraryAsset] {
        lock.withLock { _listCalls += 1 }
        return items.map(\.asset).filter { $0.capturedAt >= start && $0.capturedAt < end }
            .sorted { $0.capturedAt < $1.capturedAt }
    }

    func asset(localIdentifier: String) async -> LibraryAsset? {
        items.first { $0.asset.localIdentifier == localIdentifier }?.asset
    }

    func readOriginal(
        localIdentifier: String, allowsNetwork: Bool, receive: @escaping @Sendable (Data) -> Void
    ) async throws {
        lock.withLock { _reads.append((localIdentifier, allowsNetwork)) }
        if let beforeRead { await beforeRead() }
        guard let item = items.first(where: { $0.asset.localIdentifier == localIdentifier }) else {
            throw LibraryError.notFound
        }
        guard let chunks = item.original else { throw LibraryError.noOriginal }
        for chunk in chunks { receive(chunk) }
    }

    func image(localIdentifier: String, maxPixelSize: CGFloat) async -> UIImage? {
        lock.withLock { _imageSizes.append(maxPixelSize) }
        return items.contains { $0.asset.localIdentifier == localIdentifier } ? picture : nil
    }
}

/// A fake Immich search over a set list of assets. `duringChecksumSearch` runs inside the checksum search, on the
/// main actor, before it answers (for edits made while the resolver waits for Immich).
final class FakeImmichSearch: ImmichAssetSearch, @unchecked Sendable {
    private let lock = NSLock()
    private let assets: [ImmichAsset]
    private let failure: URLError.Code?
    private let duringChecksumSearch: (@MainActor @Sendable () async -> Void)?
    private let beforeDaySearch: (@Sendable () async -> Void)?
    private var _checksumCalls: [[String]] = []
    private var _dayCalls: [String] = []

    /// `beforeDaySearch` runs inside each day search before it answers (an Immich that does not answer yet).
    init(
        assets: [ImmichAsset] = [], failure: URLError.Code? = nil,
        duringChecksumSearch: (@MainActor @Sendable () async -> Void)? = nil,
        beforeDaySearch: (@Sendable () async -> Void)? = nil
    ) {
        self.assets = assets
        self.failure = failure
        self.duringChecksumSearch = duringChecksumSearch
        self.beforeDaySearch = beforeDaySearch
    }

    var checksumCalls: [[String]] { lock.withLock { _checksumCalls } }
    var dayCalls: [String] { lock.withLock { _dayCalls } }

    func assets(withChecksums checksums: [String]) async throws -> [String: ImmichAsset] {
        lock.withLock { _checksumCalls.append(checksums) }
        if let duringChecksumSearch { await duringChecksumSearch() }
        if let failure { throw URLError(failure) }
        var found: [String: ImmichAsset] = [:]
        for asset in assets where !asset.isTrashed && checksums.contains(asset.checksum) {
            found[asset.checksum] = asset
        }
        return found
    }

    func assets(on window: DayWindow) async throws -> [ImmichAsset] {
        lock.withLock { _dayCalls.append(window.day) }
        if let beforeDaySearch { await beforeDaySearch() }
        if let failure { throw URLError(failure) }
        return assets.filter { !$0.isTrashed && window.contains(localDateTime: $0.localDateTime) }
    }
}

enum ImmichFixtures {
    /// Immich's JSON for an asset. `localDateTime` is the wall time in `zone` with a literal `Z`, as Immich writes it.
    static func json(
        id: String, type: ImmichAssetType = .image, checksum: String, takenAt: Date, zone: TimeZone = .gmt,
        width: Int? = 4032, height: Int? = 3024, trashed: Bool = false, point: GeoPoint? = nil,
        durationMs: Int? = nil, livePhotoVideoId: String? = nil
    ) -> [String: Any] {
        let wall = DateFormatter()
        wall.locale = Locale(identifier: "en_US_POSIX")
        wall.timeZone = zone
        wall.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        let utc = ISO8601DateFormatter()
        utc.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var json: [String: Any] = [
            "id": id, "type": type.rawValue, "localDateTime": wall.string(from: takenAt),
            "fileCreatedAt": utc.string(from: takenAt), "checksum": checksum, "isTrashed": trashed,
        ]
        if let width { json["width"] = width }
        if let height { json["height"] = height }
        if let point { json["exifInfo"] = ["latitude": point.latitude, "longitude": point.longitude] }
        if let durationMs { json["duration"] = durationMs }
        if let livePhotoVideoId { json["livePhotoVideoId"] = livePhotoVideoId }
        return json
    }

    static func asset(
        id: String = UUID().uuidString.lowercased(), type: ImmichAssetType = .image, checksum: String,
        takenAt: Date, zone: TimeZone = .gmt, width: Int? = 4032, height: Int? = 3024, trashed: Bool = false,
        point: GeoPoint? = nil, durationMs: Int? = nil, livePhotoVideoId: String? = nil
    ) -> ImmichAsset {
        let json = json(
            id: id, type: type, checksum: checksum, takenAt: takenAt, zone: zone, width: width, height: height,
            trashed: trashed, point: point, durationMs: durationMs, livePhotoVideoId: livePhotoVideoId)
        return try! JSONDecoder().decode(ImmichAsset.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// A valid base64 SHA-1 that no file has in these tests: 20 bytes of `byte`.
    static func checksum(_ byte: UInt8) -> String {
        Data(repeating: byte, count: 20).base64EncodedString()
    }
}

/// A journal on this iPhone for tests: a store in a temporary folder, its sync engine and the repository.
@MainActor
final class TestJournal {
    let folder = TemporaryFolder()
    let key: JournalKey
    let store: LocalStore
    let engine: SyncEngine
    let repository: JournalRepository

    init(api: any JournalAPI = InMemoryJournalAPI(), key: JournalKey = .generate()) throws {
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        self.key = key
        store = try LocalStore(directory: folder.url)
        engine = SyncEngine(api: api, store: store)
        repository = JournalRepository(store: store, engine: engine, key: key)
    }

    /// A second repository on the same store, as the next unlock would make it.
    func reopened() -> JournalRepository {
        JournalRepository(store: store, engine: engine, key: key)
    }

    func cleanUp() { folder.cleanUp() }
}

// MARK: Today's photos fakes

/// Opens once; every `wait()` before that waits, and every one after returns at once.
final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now = lock.withLock {
                if isOpen { return true }
                waiters.append(continuation)
                return false
            }
            if now { continuation.resume() }
        }
    }

    func open() {
        let waiting = lock.withLock {
            isOpen = true
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }
}

/// A fake reverse geocoder: the name of the nearest known point within 300 m. It records each point asked and how
/// many lookups ran at the same time.
final class FakePlaceNaming: PlaceNaming, @unchecked Sendable {
    private let lock = NSLock()
    private let names: [(point: GeoPoint, name: String)]
    private var _calls: [GeoPoint] = []
    private var running = 0
    private var _mostAtOnce = 0
    let failing = Flag(false)

    init(_ names: [(point: GeoPoint, name: String)]) {
        self.names = names
    }

    var calls: [GeoPoint] { lock.withLock { _calls } }
    var mostAtOnce: Int { lock.withLock { _mostAtOnce } }

    func placeName(for point: GeoPoint) async throws -> PlaceName? {
        lock.withLock {
            _calls.append(point)
            running += 1
            _mostAtOnce = max(_mostAtOnce, running)
        }
        defer { lock.withLock { running -= 1 } }
        // Long enough for a second lookup to overlap if the gate let it.
        try? await Task.sleep(for: .milliseconds(5))
        if failing.value { throw URLError(.notConnectedToInternet) }
        return names.first { $0.point.distance(to: point) < 300 }.map { PlaceName(name: $0.name, address: "Town") }
    }
}

// MARK: Photo positions (the entry map, the Places page)

/// A point in São Paulo. Test points are measured from it.
let P = GeoPoint(latitude: -23.5617, longitude: -46.6917)

/// `point` moved `meters` north (111,195 m per degree of latitude).
func north(_ point: GeoPoint, _ meters: Double) -> GeoPoint {
    GeoPoint(latitude: point.latitude + meters / 111_195, longitude: point.longitude)
}

/// A made-up Immich asset id (a valid UUID) for `n`: "6f1c2a50-0001-4a8e-9c1d-000000000001" for 1.
func aid(_ n: Int) -> String {
    String(format: "6f1c2a50-%04d-4a8e-9c1d-%012d", n, n)
}

/// An entry on journal day `day` with the Immich photos `aid(n)` of `photos`, in that order, and `places`.
func mapEntry(_ day: String, photos: [Int] = [], places: [Place] = []) -> Entry {
    let written = Date(timeIntervalSince1970: 1_797_516_309)
    return Entry(
        id: UUID(), day: day, timeZone: "America/Sao_Paulo", createdAt: written, updatedAt: written, body: "Notes",
        media: photos.map { MediaRef(link: .immich(assetId: aid($0)), type: .photo) }, places: places)
}

extension ImmichFixtures {
    /// Immich's asset `aid(n)`, taken at noon UTC on `day`, with `point` in its EXIF when given.
    static func asset(_ n: Int, on day: String, point: GeoPoint? = nil, trashed: Bool = false) -> ImmichAsset {
        let noon = ISO8601DateFormatter().date(from: "\(day)T12:00:00Z")!
        return asset(id: aid(n), checksum: checksum(UInt8(n % 256)), takenAt: noon, trashed: trashed, point: point)
    }
}

/// A fake Immich for photo positions. The day search answers `days[day]` as given (trashed assets included, so the
/// store's own check shows); a single read answers the asset with that id, or nil (Immich's 404). `failure` fails
/// every read. `gate` holds every read; `gates` holds the reads of one day or one asset id. A read that is cancelled
/// throws `URLError(.cancelled)`, as URLSession does, unless `answersWhenCancelled` (an answer already on its way). It
/// records the day searches, the single reads and the most reads at the same time.
final class FakePositionSource: PhotoPositionReading, @unchecked Sendable {
    private let lock = NSLock()
    private let days: [String: [ImmichAsset]]
    private let assets: [String: ImmichAsset]
    private let gate: TestGate?
    private let gates: [String: TestGate]
    private let answersWhenCancelled: Bool
    private var _failure: (any Error)?
    private var _dayCalls: [String] = []
    private var _idCalls: [String] = []
    private var inFlight = 0
    private var _mostInFlight = 0

    init(
        days: [String: [ImmichAsset]] = [:], assets: [ImmichAsset] = [], failure: (any Error)? = nil,
        gate: TestGate? = nil, gates: [String: TestGate] = [:], answersWhenCancelled: Bool = false
    ) {
        self.days = days
        self.assets = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        _failure = failure
        self.gate = gate
        self.gates = gates
        self.answersWhenCancelled = answersWhenCancelled
    }

    var failure: (any Error)? {
        get { lock.withLock { _failure } }
        set { lock.withLock { _failure = newValue } }
    }

    var dayCalls: [String] { lock.withLock { _dayCalls } }
    var idCalls: [String] { lock.withLock { _idCalls } }
    var mostInFlight: Int { lock.withLock { _mostInFlight } }

    func assets(on window: DayWindow) async throws -> [ImmichAsset] {
        lock.withLock { _dayCalls.append(window.day) }
        try await read(window.day)
        return days[window.day] ?? []
    }

    func asset(id: String) async throws -> ImmichAsset? {
        lock.withLock { _idCalls.append(id) }
        try await read(id)
        return assets[id]
    }

    private func read(_ key: String) async throws {
        lock.withLock {
            inFlight += 1
            _mostInFlight = max(_mostInFlight, inFlight)
        }
        defer { lock.withLock { inFlight -= 1 } }
        await gate?.wait()
        await gates[key]?.wait()
        // Long enough for another read to overlap if the limit let it.
        try? await Task.sleep(for: .milliseconds(1))
        if Task.isCancelled, !answersWhenCancelled { throw URLError(.cancelled) }
        if let failure { throw failure }
    }
}
