import CryptoKit
import Foundation
import OpenJournalCore
import Photos
import Synchronization
import UIKit

/// How much of the photo library OpenJournal may read.
enum LibraryAccess: Sendable, Equatable {
    /// Every photo and video.
    case full
    /// Only the photos and videos the user selected for OpenJournal.
    case limited
    /// Refused or restricted: nothing.
    case denied
    /// Not asked yet.
    case notDetermined

    var canRead: Bool { self == .full || self == .limited }
}

enum LibraryError: Error, Equatable, Sendable {
    /// OpenJournal may not read the library (or not this asset, with limited access).
    case noAccess
    /// No photo or video with this identifier on this iPhone (deleted, or another device's link).
    case notFound
    /// The asset has no original photo or video resource to read.
    case noOriginal
}

/// A photo or video in this iPhone's photo library: what OpenJournal needs to list it and to link it.
struct LibraryAsset: Sendable, Hashable, Identifiable {
    let localIdentifier: String
    let type: MediaType
    /// When it was taken (`PHAsset.creationDate`).
    let capturedAt: Date
    /// `PHAsset.modificationDate`: the checksum cache is keyed by it.
    let modifiedAt: Date?
    let pixelWidth: Int
    let pixelHeight: Int
    /// Seconds; 0 for photos.
    let duration: TimeInterval
    /// Where it was taken (`PHAsset.location`), when the photo has a place. Kept in memory only: it goes into an entry
    /// only inside the sealed entry, as a place the user adds.
    var location: GeoPoint? = nil

    var id: String { localIdentifier }
}

/// The photo library as OpenJournal reads it. `PhotoKitLibrary` is the real one; tests use a fake. Read only:
/// nothing here changes the library.
protocol PhotoLibrary: Sendable {
    func access() -> LibraryAccess
    /// Asks the user when not asked yet; otherwise gives the current access.
    func requestAccess() async -> LibraryAccess
    /// The photos and videos taken in [start, end), oldest first. With limited access, only the selected ones.
    func assets(from start: Date, to end: Date) async -> [LibraryAsset]
    func asset(localIdentifier: String) async -> LibraryAsset?
    /// Streams the bytes of the asset's original resource to `receive`, chunk by chunk, in order: the original photo
    /// (for a Live Photo, its still), or the original video. Never the whole file in memory.
    func readOriginal(
        localIdentifier: String, allowsNetwork: Bool, receive: @escaping @Sendable (Data) -> Void
    ) async throws
    /// The picture of the asset, at most `maxPixelSize` on its long side. Nil when it cannot be read.
    func image(localIdentifier: String, maxPixelSize: CGFloat) async -> UIImage?
}

/// The iPhone's photo library through PhotoKit. Every call checks the access first and never asks for it, except
/// `requestAccess()`.
struct PhotoKitLibrary: PhotoLibrary {
    func access() -> LibraryAccess {
        Self.access(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    func requestAccess() async -> LibraryAccess {
        Self.access(await PHPhotoLibrary.requestAuthorization(for: .readWrite))
    }

    static func access(_ status: PHAuthorizationStatus) -> LibraryAccess {
        switch status {
        case .authorized: .full
        case .limited: .limited
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    func assets(from start: Date, to end: Date) async -> [LibraryAsset] {
        guard access().canRead else { return [] }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "creationDate >= %@ AND creationDate < %@ AND (mediaType == %d OR mediaType == %d)",
            start as NSDate, end as NSDate, PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let result = PHAsset.fetchAssets(with: options)
        return (0..<result.count).compactMap { Self.libraryAsset(result.object(at: $0)) }
    }

    func asset(localIdentifier: String) async -> LibraryAsset? {
        fetch(localIdentifier).flatMap(Self.libraryAsset)
    }

    func readOriginal(
        localIdentifier: String, allowsNetwork: Bool, receive: @escaping @Sendable (Data) -> Void
    ) async throws {
        guard access().canRead else { throw LibraryError.noAccess }
        guard let asset = fetch(localIdentifier) else { throw LibraryError.notFound }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let type = Self.originalResourceType(mediaType: asset.mediaType, available: resources.map(\.type)),
            let resource = resources.first(where: { $0.type == type })
        else { throw LibraryError.noOriginal }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowsNetwork
        let request = DataRequest()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard request.begin(continuation) else { return }
                let id = PHAssetResourceManager.default().requestData(
                    for: resource, options: options,
                    dataReceivedHandler: { data in
                        // The data lives only as long as this call: it is hashed here, not kept.
                        if !request.isDone { receive(data) }
                    },
                    completionHandler: { error in
                        request.finish(error)
                    })
                if request.started(id) { PHAssetResourceManager.default().cancelDataRequest(id) }
            }
        } onCancel: {
            if let id = request.cancel() { PHAssetResourceManager.default().cancelDataRequest(id) }
        }
    }

    func image(localIdentifier: String, maxPixelSize: CGFloat) async -> UIImage? {
        guard access().canRead, let asset = fetch(localIdentifier) else { return nil }
        let options = PHImageRequestOptions()
        // One answer only (no low-quality picture first).
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        let size = CGSize(width: maxPixelSize, height: maxPixelSize)
        let once = Once()
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset, targetSize: size, contentMode: .aspectFit, options: options
            ) { image, _ in
                // A second answer would resume the continuation twice.
                if once.claim() { continuation.resume(returning: image) }
            }
        }
    }

    /// The resource whose bytes Immich gets from the Immich app, so their SHA-1 is Immich's checksum: the original
    /// photo (also for a Live Photo: Immich's checksum is of the still) or the original video. The edited versions
    /// come only when there is no original.
    static func originalResourceType(
        mediaType: PHAssetMediaType, available: [PHAssetResourceType]
    ) -> PHAssetResourceType? {
        let order: [PHAssetResourceType] =
            switch mediaType {
            case .image: [.photo, .fullSizePhoto]
            case .video: [.video, .fullSizeVideo]
            default: []
            }
        return order.first(where: available.contains)
    }

    private func fetch(_ localIdentifier: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
    }

    private static func libraryAsset(_ asset: PHAsset) -> LibraryAsset? {
        let type: MediaType
        switch asset.mediaType {
        case .video: type = .video
        case .image: type = asset.mediaSubtypes.contains(.photoLive) ? .livePhoto : .photo
        default: return nil
        }
        guard let capturedAt = asset.creationDate else { return nil }
        return LibraryAsset(
            localIdentifier: asset.localIdentifier, type: type, capturedAt: capturedAt,
            modifiedAt: asset.modificationDate, pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight,
            duration: asset.duration, location: GeoPoint(asset.location))
    }

    /// One PhotoKit data request and its continuation. The request finishes once: by PhotoKit's completion, or by the
    /// task's cancellation, whichever comes first.
    private final class DataRequest: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Void, Error>?
            var id: PHAssetResourceDataRequestID?
            var cancelled = false
            var done = false
        }

        private let state = Mutex(State())

        var isDone: Bool { state.withLock { $0.done } }

        /// Keeps the continuation. False (and the continuation resumed) when the task was cancelled already.
        func begin(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
            let cancelled = state.withLock { state in
                if state.cancelled {
                    state.done = true
                    return true
                }
                state.continuation = continuation
                return false
            }
            if cancelled { continuation.resume(throwing: CancellationError()) }
            return !cancelled
        }

        /// Keeps the request id. True when the task was cancelled meanwhile: the caller cancels the request.
        func started(_ id: PHAssetResourceDataRequestID) -> Bool {
            state.withLock { state in
                state.id = id
                return state.cancelled
            }
        }

        func finish(_ error: Error?) {
            let continuation = state.withLock { state in
                state.done = true
                defer { state.continuation = nil }
                return state.continuation
            }
            if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
        }

        /// Ends the wait with `CancellationError`. Returns the request id to cancel, when the request started.
        func cancel() -> PHAssetResourceDataRequestID? {
            let (continuation, id) = state.withLock { state in
                state.cancelled = true
                state.done = true
                defer { state.continuation = nil }
                return (state.continuation, state.id)
            }
            continuation?.resume(throwing: CancellationError())
            return id
        }
    }
}

/// True for the first `claim()` only, from any thread.
final class Once: Sendable {
    private let claimed = Mutex(false)

    func claim() -> Bool {
        claimed.withLock { claimed in
            defer { claimed = true }
            return !claimed
        }
    }
}

/// A SHA-1 fed chunk by chunk from any thread.
final class SHA1Stream: Sendable {
    private let hasher = Mutex(Insecure.SHA1())

    func update(_ data: Data) {
        hasher.withLock { $0.update(data: data) }
    }

    /// Base64 of the 20-byte digest, with padding: the form of Immich's `checksum`.
    func base64() -> String {
        hasher.withLock { Data($0.finalize()).base64EncodedString() }
    }
}

/// Photos and videos still on this iPhone: the library's photos of a day, the SHA-1 of an original (Immich's checksum),
/// the pictures of pending links, and a day's Today's-photos list.
///
/// The checksums are cached on this iPhone per asset and modification date, in one protected file in Caches. The file
/// holds no entry content and no asset identifier: its keys are SHA-256 hashes. Nothing here uploads to Immich, changes
/// the library, or logs identifiers.
actor LibraryPhotos: PendingPhotoLoading {
    /// The long side of a pending photo's picture, in pixels, per Immich size.
    static func maxPixelSize(_ size: ImmichMediaSize) -> CGFloat {
        switch size {
        case .thumbnail: 500
        case .preview: 1600
        }
    }

    static var defaultCacheFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("library-checksums.json")
    }

    /// Readable only while the iPhone is unlocked, or while the file is open.
    static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]

    nonisolated let library: any PhotoLibrary
    let cacheFile: URL
    let cacheCapacity: Int
    /// How long `dayPhotos` waits for Immich's day search before it gives the iPhone's photos with the offline note.
    let immichDeadline: Duration

    private struct Cached: Codable {
        var sha1: String
        /// Last use (seconds since 1970): the least recently used go first above the capacity.
        var used: Double
    }

    private struct CacheFile: Codable {
        var version = 1
        var records: [String: Cached]
    }

    private var cache: [String: Cached] = [:]
    private var cacheLoaded = false
    private var cacheChanged = false
    /// The last `used` stamp given: stamps only grow, so the order of use is exact.
    private var lastUse: Double = 0

    init(
        library: any PhotoLibrary = PhotoKitLibrary(), cacheFile: URL = LibraryPhotos.defaultCacheFile,
        cacheCapacity: Int = 20_000, immichDeadline: Duration = .seconds(7)
    ) {
        self.library = library
        self.cacheFile = cacheFile
        self.cacheCapacity = cacheCapacity
        self.immichDeadline = immichDeadline
    }

    // MARK: Access and assets

    nonisolated func access() -> LibraryAccess { library.access() }

    func requestAccess() async -> LibraryAccess { await library.requestAccess() }

    /// The photos and videos taken on `day` ("yyyy-MM-dd", from `startHour`:00 of that day to `startHour`:00 of the
    /// next day in `timeZone`; 00:00 to 24:00 by default), oldest first. Empty without access or for a day that does
    /// not exist.
    func assets(onDay day: String, timeZone: TimeZone = .current, startHour: Int = 0) async -> [LibraryAsset] {
        guard library.access().canRead, let range = Self.range(ofDay: day, in: timeZone, startHour: startHour) else {
            return []
        }
        return await library.assets(from: range.start, to: range.end)
    }

    func asset(localIdentifier: String) async -> LibraryAsset? {
        guard library.access().canRead else { return nil }
        return await library.asset(localIdentifier: localIdentifier)
    }

    /// `startHour`:00 of `day` and `startHour`:00 of the next day in `timeZone` (00:00 and the next 00:00 by default).
    static func range(ofDay day: String, in timeZone: TimeZone, startHour: Int = 0) -> (start: Date, end: Date)? {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        guard day.count == 10, parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]),
            let dayOfMonth = Int(parts[2]), (0..<24).contains(startHour)
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let midnight = calendar.date(from: DateComponents(year: year, month: month, day: dayOfMonth)),
            calendar.dateComponents([.year, .month, .day], from: midnight)
                == DateComponents(year: year, month: month, day: dayOfMonth),
            let nextMidnight = calendar.date(byAdding: .day, value: 1, to: midnight)
        else { return nil }
        guard startHour > 0 else { return (midnight, nextMidnight) }
        let next = calendar.dateComponents([.year, .month, .day], from: nextMidnight)
        guard
            let start = calendar.date(
                from: DateComponents(year: year, month: month, day: dayOfMonth, hour: startHour)),
            let end = calendar.date(
                from: DateComponents(year: next.year, month: next.month, day: next.day, hour: startHour))
        else { return nil }
        return (start, end)
    }

    /// The calendar day after `day` ("yyyy-MM-dd"), or nil for a day that does not exist.
    static func dayAfter(_ day: String) -> String? {
        guard let range = range(ofDay: day, in: .gmt) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let c = calendar.dateComponents([.year, .month, .day], from: range.end)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    // MARK: Checksums

    /// The SHA-1 of the asset's original resource, in base64 like Immich's `checksum`. Streamed: a video is never
    /// held in memory. From the cache when this asset at this modification date was hashed before. With
    /// `allowsNetwork`, an original that is only in iCloud is downloaded to hash it.
    func sha1(of asset: LibraryAsset, allowsNetwork: Bool = false) async throws -> String {
        defer { saveCacheIfChanged() }
        return try await checksum(of: asset, allowsNetwork: allowsNetwork)
    }

    /// A pending link for the asset: its identifier, the SHA-1 of its original, its capture time and its size.
    func pendingPhoto(for asset: LibraryAsset, allowsNetwork: Bool = true) async throws -> PendingPhoto {
        PendingPhoto(
            localIdentifier: asset.localIdentifier,
            sha1Base64: try await sha1(of: asset, allowsNetwork: allowsNetwork),
            capturedAt: asset.capturedAt, pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight)
    }

    /// The link to add for a library photo: the Immich asset when Immich has the same file (same SHA-1), else a pending
    /// link. Immich offline or not set: a pending link (`PendingResolver` links it later).
    func mediaRef(for asset: LibraryAsset, immich: (any ImmichAssetSearch)?) async throws -> MediaRef {
        let photo = try await pendingPhoto(for: asset)
        return await links(for: [(photo: photo, type: asset.type)], immich: immich)[0]
    }

    /// The links to add for library photos, in their order, as `mediaRef(for:immich:)` gives them; nil for one that
    /// cannot be read. All are hashed first, then Immich is asked once for all their checksums, within one
    /// `immichDeadline`: an Immich that does not answer holds the picks back once, not once per photo.
    func mediaRefs(for assets: [LibraryAsset], immich: (any ImmichAssetSearch)?) async -> [MediaRef?] {
        var photos: [PendingPhoto?] = []
        for asset in assets {
            photos.append(try? await pendingPhoto(for: asset))
        }
        let read = zip(photos, assets).compactMap { pair in pair.0.map { (photo: $0, type: pair.1.type) } }
        var made = await links(for: read, immich: immich)[...]
        return photos.map { $0 == nil ? nil : made.popFirst() }
    }

    /// An Immich link for each photo whose file Immich has, else a pending link. One search for all; Immich that does
    /// not answer within `immichDeadline` gives pending links (the resolver links them later).
    private func links(
        for photos: [(photo: PendingPhoto, type: MediaType)], immich: (any ImmichAssetSearch)?
    ) async -> [MediaRef] {
        let sums = Set(photos.map { $0.photo.sha1Base64 }).sorted()
        var found: [String: ImmichAsset] = [:]
        if let immich, !sums.isEmpty {
            let search = Task { (try? await immich.assets(withChecksums: sums)) ?? [:] }
            if let answer = await Deadline.value(of: search, within: immichDeadline) {
                found = answer
            } else {
                search.cancel()
            }
        }
        return photos.map { item in
            if let asset = found[item.photo.sha1Base64], ImmichMedia.isAssetId(asset.id) {
                return MediaRef(link: .immich(assetId: asset.id), type: item.type)
            }
            return MediaRef(link: .pending(item.photo), type: item.type)
        }
    }

    /// How many photos or videos on this iPhone were taken within `ImmichMatch.timeTolerance` of `photo`, of its kind
    /// and pixel size (the photo itself included). Nil when the library cannot be read.
    func countSimilar(to photo: PendingPhoto, type: MediaType) async -> Int? {
        guard library.access().canRead else { return nil }
        let tolerance = ImmichMatch.timeTolerance
        let near = await library.assets(
            from: photo.capturedAt.addingTimeInterval(-tolerance),
            to: photo.capturedAt.addingTimeInterval(tolerance + 0.001))
        return near.filter {
            ImmichMatch.isSameKind($0.type, type)
                && ImmichMatch.isSameSize($0.pixelWidth, $0.pixelHeight, photo.pixelWidth, photo.pixelHeight)
                && abs($0.capturedAt.timeIntervalSince(photo.capturedAt)) <= tolerance
        }.count
    }

    /// True when this iPhone can confirm a time match for `photo` (`PendingResolver`): OpenJournal sees the whole
    /// library, the photo is still here as it was linked (its kind, its size, its time), and no other photo or video
    /// here has that kind and size within `ImmichMatch.timeTolerance`. With limited access, or for a photo this iPhone
    /// does not have (deleted, outside the limited selection, a link made on another device), a burst twin cannot be
    /// ruled out: false.
    func confirmsTimeMatch(for photo: PendingPhoto, type: MediaType) async -> Bool {
        guard library.access() == .full, let asset = await library.asset(localIdentifier: photo.localIdentifier),
            ImmichMatch.isSameKind(asset.type, type),
            ImmichMatch.isSameSize(asset.pixelWidth, asset.pixelHeight, photo.pixelWidth, photo.pixelHeight),
            abs(asset.capturedAt.timeIntervalSince(photo.capturedAt)) <= ImmichMatch.timeTolerance
        else { return false }
        return await countSimilar(to: photo, type: type) == 1
    }

    private func checksum(of asset: LibraryAsset, allowsNetwork: Bool) async throws -> String {
        loadCacheIfNeeded()
        let key = Self.cacheKey(asset)
        if let hit = cache[key] {
            cache[key]?.used = nextUse()
            return hit.sha1
        }
        let stream = SHA1Stream()
        try await library.readOriginal(
            localIdentifier: asset.localIdentifier, allowsNetwork: allowsNetwork, receive: { stream.update($0) })
        try Task.checkCancellation()
        let sha1 = stream.base64()
        cache[key] = Cached(sha1: sha1, used: nextUse())
        cacheChanged = true
        return sha1
    }

    /// SHA-256 of the identifier and the modification date, in hex: the file names no asset.
    static func cacheKey(_ asset: LibraryAsset) -> String {
        let modified = asset.modifiedAt.map { String($0.timeIntervalSince1970) } ?? "-"
        return SHA256.hash(data: Data("\(asset.localIdentifier)\n\(modified)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func loadCacheIfNeeded() {
        guard !cacheLoaded else { return }
        cacheLoaded = true
        // No file yet, removed by the system, or damaged: start empty. It is only a cache.
        guard let data = try? Data(contentsOf: cacheFile),
            let file = try? JSONDecoder().decode(CacheFile.self, from: data), file.version == 1
        else { return }
        cache = file.records
        lastUse = cache.values.map(\.used).max() ?? 0
    }

    private func nextUse() -> Double {
        lastUse = max(Date().timeIntervalSince1970, lastUse + 0.000_001)
        return lastUse
    }

    private func saveCacheIfChanged() {
        guard cacheChanged else { return }
        cacheChanged = false
        if cache.count > cacheCapacity {
            let keep = cache.sorted { $0.value.used > $1.value.used }.prefix(cacheCapacity * 9 / 10)
            cache = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        guard let data = try? JSONEncoder().encode(CacheFile(records: cache)) else { return }
        try? FileManager.default.createDirectory(
            at: cacheFile.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        try? data.write(to: cacheFile, options: Self.writeOptions)
    }

    // MARK: Pictures of pending links

    /// The picture of a photo that is still only on this iPhone. Nil without access, or when this iPhone does not have
    /// it (deleted, not in the limited selection, or a link made on another device). Never asks for access.
    nonisolated func image(for photo: PendingPhoto, size: ImmichMediaSize) async -> UIImage? {
        await image(localIdentifier: photo.localIdentifier, size: size)
    }

    /// The picture of a photo still only on this iPhone, just big enough to fill a cell of `fill` pixels (at most the
    /// preview size). The photo's own size says how big; either orientation is covered.
    nonisolated func image(for photo: PendingPhoto, fill: PixelSize) async -> UIImage? {
        guard library.access().canRead else { return nil }
        let longSide = max(
            fill.longSideToFill(sourceWidth: photo.pixelWidth, sourceHeight: photo.pixelHeight),
            fill.longSideToFill(sourceWidth: photo.pixelHeight, sourceHeight: photo.pixelWidth))
        let maxPixelSize = min(CGFloat(longSide), Self.maxPixelSize(.preview))
        return await library.image(localIdentifier: photo.localIdentifier, maxPixelSize: maxPixelSize)
    }

    /// The picture of a library photo or video (for example an "On iPhone" cell of Today's photos). Never asks for
    /// access.
    nonisolated func image(localIdentifier: String, size: ImmichMediaSize) async -> UIImage? {
        guard library.access().canRead else { return nil }
        return await library.image(localIdentifier: localIdentifier, maxPixelSize: Self.maxPixelSize(size))
    }

    // MARK: Today's photos

    /// A day's photos for Today's photos: Immich's assets of the day, and the iPhone's photos of the day that Immich
    /// does not have yet (`.onIPhone`). Immich has an iPhone photo when it has its SHA-1 (`assets(withChecksums:)`),
    /// or else exactly one asset of the day taken within 1 s with the same kind and size (an edited or converted copy)
    /// while this iPhone has no second such photo. Immich offline or not set: the iPhone's photos only, with
    /// `immichOffline`. Hashing never downloads from iCloud here: an original that is not on the iPhone counts by time
    /// and size only.
    ///
    /// The day runs from `startHour`:00 to `startHour`:00 of the next day (local time; Immich by its local wall time).
    /// Today's photos uses `EntryDay.dayEndsAtHour`, so a photo taken after midnight belongs to the evening before.
    ///
    /// `progress` gets the list as it grows: Immich's assets of the day as soon as Immich answers (`checking` counts
    /// the iPhone photos hashed so far), then once per hashed iPhone photo. The first list of a day can wait on hashing
    /// long videos; the answer is the full list (`checking` nil).
    ///
    /// Immich that gives no answer within `immichDeadline` (a network that drops the packets: the request only fails
    /// at the session's timeout) does not hold the iPhone's photos back: `progress` gets them with `immichOffline`,
    /// unhashed. When Immich answers later, the lists go on as above; when it fails, that offline list is the answer.
    func dayPhotos(
        _ day: String, timeZone: TimeZone = .current, startHour: Int = 0, immich: (any ImmichAssetSearch)?,
        progress: (@Sendable (DayPhotos) -> Void)? = nil
    ) async -> DayPhotos {
        let access = library.access()
        guard let window = try? DayWindow(day: day), let nextDay = Self.dayAfter(day),
            Self.range(ofDay: day, in: timeZone, startHour: startHour) != nil
        else {
            return DayPhotos(items: [], immichOffline: false, access: access)
        }
        let local = await assets(onDay: day, timeZone: timeZone, startHour: startHour)
        let offline = DayPhotos(items: local.map(DayPhotos.Item.onIPhone), immichOffline: true, access: access)
        guard let immich, !Task.isCancelled else { return offline }
        let next = startHour > 0 ? try? DayWindow(day: nextDay) : nil
        let search = Task {
            await Self.immichAssets(day: window, nextDay: next, startHour: startHour, immich: immich)
        }
        let dayAssets: [ImmichAsset]?
        switch await Deadline.value(of: search, within: immichDeadline) {
        case .some(let answer):
            dayAssets = answer
        case .none:
            // No answer yet: the iPhone's photos now, with the note. Immich may still answer.
            progress?(offline)
            dayAssets = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
        }
        guard let dayAssets, !Task.isCancelled else { return offline }

        // Photos first, then videos from the shortest: a long video does not hold up the rest.
        let hashOrder = local.sorted { a, b in
            let keyA = (a.type == .video ? 1 : 0, a.duration)
            let keyB = (b.type == .video ? 1 : 0, b.duration)
            return keyA < keyB
        }
        let immichOnly = dayAssets.map(DayPhotos.Item.immich)
        if !local.isEmpty {
            progress?(DayPhotos(
                items: immichOnly, immichOffline: false, access: access,
                checking: DayPhotos.Checking(done: 0, total: local.count)))
        }
        var sums: [String: String] = [:]
        for (index, asset) in hashOrder.enumerated() {
            guard !Task.isCancelled else { break }
            if let sum = try? await checksum(of: asset, allowsNetwork: false) { sums[asset.localIdentifier] = sum }
            progress?(DayPhotos(
                items: immichOnly, immichOffline: false, access: access,
                checking: DayPhotos.Checking(done: index + 1, total: local.count)))
        }
        saveCacheIfChanged()
        let wanted = Set(sums.values).sorted()
        let found = wanted.isEmpty ? [:] : ((try? await immich.assets(withChecksums: wanted)) ?? [:])

        var items = immichOnly
        var shown = Set(dayAssets.map(\.id))
        let claimed = Set(found.values.map(\.id))
        for asset in local {
            if let sum = sums[asset.localIdentifier], let match = found[sum] {
                // In Immich, maybe under another day (time zone): show Immich's copy.
                if shown.insert(match.id).inserted { items.append(.immich(match)) }
                continue
            }
            let candidates = ImmichMatch.candidates(
                capturedAt: asset.capturedAt, width: asset.pixelWidth, height: asset.pixelHeight, type: asset.type,
                in: dayAssets)
            let twins = local.filter {
                ImmichMatch.isSameKind($0.type, asset.type)
                    && ImmichMatch.isSameSize($0.pixelWidth, $0.pixelHeight, asset.pixelWidth, asset.pixelHeight)
                    && abs($0.capturedAt.timeIntervalSince(asset.capturedAt)) <= ImmichMatch.timeTolerance
            }
            if candidates.count == 1, twins.count == 1, !claimed.contains(candidates[0].id) { continue }
            items.append(.onIPhone(asset))
        }
        items.sort { $0.capturedAt != $1.capturedAt ? $0.capturedAt < $1.capturedAt : $0.id < $1.id }
        return DayPhotos(items: items, immichOffline: false, access: access)
    }

    /// The same list as `dayPhotos`, as a stream: each `progress` list, then the full list, then the end. Stopping the
    /// reading (or cancelling its task) stops the work.
    nonisolated func dayPhotoUpdates(
        _ day: String, timeZone: TimeZone = .current, startHour: Int = 0, immich: (any ImmichAssetSearch)?
    ) -> AsyncStream<DayPhotos> {
        AsyncStream { continuation in
            let task = Task {
                let final = await self.dayPhotos(
                    day, timeZone: timeZone, startHour: startHour, immich: immich,
                    progress: { continuation.yield($0) })
                if !Task.isCancelled { continuation.yield(final) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Immich's assets of the day by local wall time, from `startHour`:00 of `day` to `startHour`:00 of `nextDay` (one
    /// day search, or two at the same time when the day starts after midnight), oldest first. Nil when Immich cannot
    /// answer.
    private static func immichAssets(
        day: DayWindow, nextDay: DayWindow?, startHour: Int, immich: any ImmichAssetSearch
    ) async -> [ImmichAsset]? {
        guard startHour > 0 else { return try? await immich.assets(on: day) }
        guard let nextDay else { return nil }
        async let firstSearch = try? immich.assets(on: day)
        async let secondSearch = try? immich.assets(on: nextDay)
        guard let first = await firstSearch, let second = await secondSearch else { return nil }
        let hour = String(format: "%02d", startHour)
        let from = "\(day.day)T\(hour)"
        let to = "\(nextDay.day)T\(hour)"
        var seen = Set<String>()
        // Immich writes local wall time with a literal `Z`: the strings sort in time order.
        return (first + second)
            .filter { $0.localDateTime >= from && $0.localDateTime < to && seen.insert($0.id).inserted }
            .sorted { $0.localDateTime < $1.localDateTime }
    }
}

/// One day's list for Today's photos, oldest first.
struct DayPhotos: Sendable, Equatable {
    enum Item: Sendable, Hashable, Identifiable {
        /// In Immich: add it as `.immich(assetId:)`.
        case immich(ImmichAsset)
        /// Only on this iPhone ("On iPhone"): add it with `LibraryPhotos.pendingPhoto(for:)`.
        case onIPhone(LibraryAsset)

        var id: String {
            switch self {
            case .immich(let asset): "immich/" + asset.id
            case .onIPhone(let asset): "library/" + asset.localIdentifier
            }
        }

        var capturedAt: Date {
            switch self {
            case .immich(let asset): asset.fileCreatedAt
            case .onIPhone(let asset): asset.capturedAt
            }
        }
    }

    /// How many of the day's iPhone photos were checked against Immich so far.
    struct Checking: Sendable, Equatable {
        var done: Int
        var total: Int
    }

    var items: [Item]
    /// Immich could not be asked (offline or not set): every iPhone photo shows as on this iPhone.
    var immichOffline: Bool
    var access: LibraryAccess
    /// Set while the iPhone photos are still being checked (a list given to `progress`): `items` holds Immich's assets
    /// only. Nil in the full list.
    var checking: Checking? = nil
}
