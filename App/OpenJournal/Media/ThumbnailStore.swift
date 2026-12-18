import CryptoKit
import Foundation
import ImageIO
import OpenJournalCore
import Synchronization
import UIKit

/// The size of a cell in pixels. A picture decoded for it (`ThumbnailStore.decode(_:fill:)`) is just big enough to
/// fill it: never the full picture, and never larger than the picture itself.
struct PixelSize: Hashable, Sendable {
    var width: Int
    var height: Int

    /// `points` at `scale`, rounded up. Nil for an empty size.
    init?(points: CGSize, scale: CGFloat) {
        let width = Int((points.width * scale).rounded(.up))
        let height = Int((points.height * scale).rounded(.up))
        guard width > 0, height > 0 else { return nil }
        self.init(width: width, height: height)
    }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// The long side, in pixels, of a picture of `sourceWidth` × `sourceHeight` scaled down to just fill this size
    /// (aspect fill). Never more than the picture's own long side.
    func longSideToFill(sourceWidth: Int, sourceHeight: Int) -> Int {
        guard sourceWidth > 0, sourceHeight > 0 else { return max(width, height) }
        let scale = min(1, max(Double(width) / Double(sourceWidth), Double(height) / Double(sourceHeight)))
        return max(1, Int((Double(max(sourceWidth, sourceHeight)) * scale).rounded(.up)))
    }
}

/// One cached picture: an Immich asset at one size, decoded whole or scaled down to fill a cell (`fill`).
struct ThumbnailKey: Hashable, Sendable {
    let assetId: String
    let size: ImmichMediaSize
    /// Nil: the whole picture. Otherwise the memory keeps the picture decoded for this cell size only; the disk keeps
    /// the file Immich sent, once per asset and size.
    var fill: PixelSize? = nil

    /// The file name on disk: the SHA-256 of the size and the id, in hex (the same for every `fill`). The folder shows
    /// no asset id, and no id can name a path outside the folder.
    var fileName: String {
        SHA256.hash(data: Data("\(size.rawValue)/\(assetId)".utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func isFileName(_ name: String) -> Bool {
        name.count == 64 && name.allSatisfy(\.isHexDigit)
    }
}

/// Least-recently-used order with a cost per key. A value type, so tests can drive it alone.
struct LRUIndex<Key: Hashable & Sendable>: Sendable {
    private struct Slot: Sendable {
        var cost: Int
        var stamp: UInt64
    }

    private var slots: [Key: Slot] = [:]
    private var clock: UInt64 = 0
    private(set) var totalCost = 0

    var count: Int { slots.count }
    var keys: [Key] { Array(slots.keys) }

    func contains(_ key: Key) -> Bool { slots[key] != nil }

    /// Adds `key` as the most recently used, or gives it a new cost and makes it the most recently used.
    mutating func insert(_ key: Key, cost: Int) {
        clock += 1
        if let old = slots[key] { totalCost -= old.cost }
        slots[key] = Slot(cost: cost, stamp: clock)
        totalCost += cost
    }

    /// Makes `key` the most recently used. False when the index does not hold it.
    @discardableResult
    mutating func touch(_ key: Key) -> Bool {
        guard slots[key] != nil else { return false }
        clock += 1
        slots[key]?.stamp = clock
        return true
    }

    mutating func remove(_ key: Key) {
        if let old = slots.removeValue(forKey: key) { totalCost -= old.cost }
    }

    mutating func removeAll() {
        slots = [:]
        totalCost = 0
    }

    /// Removes the least recently used keys until the total cost is at most `capacity`. Returns them, oldest first.
    mutating func evict(toFit capacity: Int) -> [Key] {
        var evicted: [Key] = []
        while totalCost > capacity, let oldest = slots.min(by: { $0.value.stamp < $1.value.stamp }) {
            slots[oldest.key] = nil
            totalCost -= oldest.value.cost
            evicted.append(oldest.key)
        }
        return evicted
    }
}

/// Thumbnails and previews from Immich: decoded pictures in memory, and the files Immich sent on disk.
///
/// Memory: least recently used out above `memoryCapacity` (decoded bytes). `clearMemory()` empties it; the app calls
/// it when the journal locks. A load that started before a clear does not put its picture back in memory.
///
/// Disk: one file per asset and size in `directory` (`Caches/thumbnails`), written with `.completeUnlessOpen`
/// protection, least recently used out above `diskCapacity` (300 MB). The order survives a restart through the
/// files' modification dates. Nothing here logs asset ids.
final class ThumbnailStore: Sendable {
    static let defaultDiskCapacity = 300 * 1024 * 1024
    static let defaultMemoryCapacity = 64 * 1024 * 1024

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("thumbnails", isDirectory: true)
    }

    let disk: ThumbnailDisk
    let memoryCapacity: Int
    private let memory = Mutex(Memory())

    private struct Memory: Sendable {
        var index = LRUIndex<ThumbnailKey>()
        var images: [ThumbnailKey: UIImage] = [:]
        /// Bumped by `clearMemory()`.
        var generation = 0
    }

    init(
        directory: URL = ThumbnailStore.defaultDirectory, diskCapacity: Int = ThumbnailStore.defaultDiskCapacity,
        memoryCapacity: Int = ThumbnailStore.defaultMemoryCapacity
    ) {
        disk = ThumbnailDisk(directory: directory, capacity: diskCapacity)
        self.memoryCapacity = memoryCapacity
    }

    // MARK: Memory

    /// The picture when it is in memory, without waiting.
    func memoryImage(for key: ThumbnailKey) -> UIImage? {
        memory.withLock { memory in
            guard let image = memory.images[key] else { return nil }
            memory.index.touch(key)
            return image
        }
    }

    /// Changes on every `clearMemory()`. Read it before a load starts and pass it to `store(_:for:generation:)`.
    var generation: Int { memory.withLock { $0.generation } }

    var memoryCount: Int { memory.withLock { $0.images.count } }

    /// Drops every decoded picture. Loads that started before this call keep their pictures out of memory.
    func clearMemory() {
        memory.withLock { memory in
            memory.images = [:]
            memory.index.removeAll()
            memory.generation += 1
        }
    }

    // MARK: Memory and disk

    /// The picture from memory, else from disk (then it is kept in memory too). Nil when neither has it.
    @concurrent
    func image(for key: ThumbnailKey) async -> UIImage? {
        if let image = memoryImage(for: key) { return image }
        let generation = generation
        guard let data = await disk.data(for: key), let image = Self.decode(data, fill: key.fill) else { return nil }
        remember(image, for: key, generation: generation)
        return image
    }

    /// Keeps `data` (a picture file from Immich) on disk and its picture in memory, and returns the picture. Nil when
    /// `data` is not a picture; then nothing is kept. `generation` is `generation` as read before the load started:
    /// when the memory was cleared since, the picture stays out of memory.
    @concurrent
    func store(_ data: Data, for key: ThumbnailKey, generation: Int) async -> UIImage? {
        guard let image = Self.decode(data, fill: key.fill) else { return nil }
        await disk.write(data, for: key)
        remember(image, for: key, generation: generation)
        return image
    }

    private func remember(_ image: UIImage, for key: ThumbnailKey, generation: Int) {
        let cost = Self.cost(of: image)
        guard cost <= memoryCapacity else { return }
        memory.withLock { memory in
            guard memory.generation == generation else { return }
            memory.images[key] = image
            memory.index.insert(key, cost: cost)
            for old in memory.index.evict(toFit: memoryCapacity) { memory.images[old] = nil }
        }
    }

    /// Decodes now, so a list that shows the picture does not decode it on the main thread.
    static func decode(_ data: Data) -> UIImage? {
        guard let image = UIImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
    }

    /// Decodes the whole picture (`fill` nil), or a copy scaled down to just fill `fill` (ImageIO, without decoding
    /// the whole picture first): a timeline card never holds a full-size preview.
    static func decode(_ data: Data, fill: PixelSize?) -> UIImage? {
        guard let fill else { return decode(data) }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
            CGImageSourceGetCount(source) > 0,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        var width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        var height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        // EXIF orientations 5 to 8 turn the picture a quarter.
        if let orientation = properties[kCGImagePropertyOrientation] as? UInt32, orientation >= 5 {
            swap(&width, &height)
        }
        let options =
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: fill.longSideToFill(sourceWidth: width, sourceHeight: height),
            ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: image)
    }

    /// Decoded bytes.
    static func cost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage { return cgImage.bytesPerRow * cgImage.height }
        return Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    }
}

/// The disk half of `ThumbnailStore`: one file per key in `directory`, least recently used out above `capacity` bytes.
/// It reads the folder on first use.
actor ThumbnailDisk {
    /// Readable only while the iPhone is unlocked, or while a file is open; new files can still be written when it
    /// locks.
    static let protection = FileProtectionType.completeUnlessOpen
    static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]

    let directory: URL
    let capacity: Int
    private var index = LRUIndex<String>()
    private var loaded = false

    init(directory: URL, capacity: Int) {
        self.directory = directory
        self.capacity = capacity
    }

    /// The bytes of the files kept now.
    var usage: Int {
        loadIfNeeded()
        return index.totalCost
    }

    /// The file names kept now (for tests).
    var fileNames: Set<String> {
        loadIfNeeded()
        return Set(index.keys)
    }

    func data(for key: ThumbnailKey) -> Data? {
        loadIfNeeded()
        let name = key.fileName
        guard index.contains(name) else { return nil }
        let url = directory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else {
            // The system may empty Caches while the app does not run. A file that cannot be read now (protected
            // while the iPhone is locked) stays counted.
            if !FileManager.default.fileExists(atPath: url.path) { index.remove(name) }
            return nil
        }
        index.touch(name)
        // The order must survive a restart.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    func write(_ data: Data, for key: ThumbnailKey) {
        loadIfNeeded()
        guard data.count <= capacity else { return }
        let name = key.fileName
        let url = directory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: Self.writeOptions)
        } catch {
            // The system may have removed the folder.
            makeDirectory()
            guard (try? data.write(to: url, options: Self.writeOptions)) != nil else { return }
        }
        index.insert(name, cost: data.count)
        for old in index.evict(toFit: capacity) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(old))
        }
    }

    private func makeDirectory() {
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: Self.protection])
    }

    /// Reads the folder: the files in order of last use (modification date), then trims it to `capacity`. Files that
    /// are not cache files (a write cut short) are deleted.
    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        makeDirectory()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        let urls =
            (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys), options: [])) ?? []
        var files: [(name: String, date: Date, size: Int)] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            let name = url.lastPathComponent
            guard ThumbnailKey.isFileName(name) else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            files.append((name, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0))
        }
        for file in files.sorted(by: { $0.date < $1.date }) { index.insert(file.name, cost: file.size) }
        for old in index.evict(toFit: capacity) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(old))
        }
    }
}
