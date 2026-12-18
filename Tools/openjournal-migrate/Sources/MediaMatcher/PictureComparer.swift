import CryptoKit
import Foundation
import OpenJournalCore
import Vision

/// Compares an export file with an Immich asset. Lower means more similar.
public protocol PictureComparer: Sendable {
    func distance(exportFile: URL, immichAssetId: String) async throws -> Float
    /// A hint that `exportFile` is about to be compared with these candidates, so their
    /// pictures can be fetched together. Errors are ignored here; `distance` reports them.
    func prepare(exportFile: URL, immichAssetIds: [String]) async
}

extension PictureComparer {
    public func prepare(exportFile: URL, immichAssetIds: [String]) async {}
}

public enum VisionComparerError: Error, Equatable, Sendable {
    /// Immich answered 404 for the thumbnail. Remembered, never asked again.
    case thumbnailMissing
    case http(Int)
    case unreadablePicture
    case noFeaturePrint
}

/// Compares pictures with Vision feature prints: the export file (at most 512 px; a video's
/// frame at 0.5 s) against the Immich `thumbnail`. Everything it fetches or computes is
/// cached under `cache`, so a rerun downloads nothing twice:
/// `immich/<id>.jpg` (the bytes as Immich sends them), `prints/<id>.print`,
/// `prints/export-<sha256 of the export path>.print`, and `missing.json`.
public actor VisionComparer: PictureComparer {
    static let maxPixel = 512
    static let memoryLimit = 4000

    private let client: ImmichClient
    private let session: URLSession
    private let cache: URL
    private let gate = DownloadGate(limit: 4)
    private var missing: Set<String>
    private var exportPrints: [String: VNFeaturePrintObservation] = [:]
    /// Export files whose print failed in this run: a bad file costs one decode, no downloads.
    private var failedExports: [String: VisionComparerError] = [:]
    private var immichPrints: [String: VNFeaturePrintObservation] = [:]
    /// Export files decoded for a print (for tests).
    private(set) var exportDecodes = 0

    /// `session` loads the thumbnails; the default is ephemeral, so nothing lands in a
    /// shared URL cache outside `cache`.
    public init(
        client: ImmichClient, cache: URL,
        session: URLSession = URLSession(configuration: .ephemeral)
    ) {
        self.client = client
        self.session = session
        self.cache = cache
        let fm = FileManager.default
        for sub in ["immich", "prints"] {
            try? fm.createDirectory(
                at: cache.appendingPathComponent(sub), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        missing = Self.missingThumbnails(cache: cache)
    }

    /// The Immich ids that have no thumbnail, as remembered in `cache/missing.json`.
    public static func missingThumbnails(cache: URL) -> Set<String> {
        let list = (try? Data(contentsOf: cache.appendingPathComponent("missing.json")))
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) }
        return Set(list ?? [])
    }

    /// Where the thumbnail of `immichAssetId` is cached.
    public static func thumbnailFile(cache: URL, immichAssetId: String) -> URL {
        cache.appendingPathComponent("immich/\(fileName(immichAssetId)).jpg")
    }

    /// The id itself when it is a plain identifier, so a strange id never escapes the folder.
    static func fileName(_ id: String) -> String {
        let plain = !id.isEmpty && id.count <= 100
            && id.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_"
            }
        return plain ? id : "h-" + sha256Hex(id)
    }

    /// The cache file name of an export file's feature print. It changes with the file's size
    /// and modification time, so a replaced file is never compared by its old print.
    static func exportPrintName(_ file: URL) -> String {
        "export-\(exportKey(file)).print"
    }

    private static func exportKey(_ file: URL) -> String {
        FileStamp.key(file, name: file.standardizedFileURL.path)
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: PictureComparer

    public func distance(exportFile: URL, immichAssetId id: String) async throws -> Float {
        if missing.contains(id) { throw VisionComparerError.thumbnailMissing }
        let ours = try await exportPrint(exportFile)
        let theirs = try await immichPrint(id)
        var d: Float = 0
        try ours.computeDistance(&d, to: theirs)
        return d
    }

    public func prepare(exportFile: URL, immichAssetIds ids: [String]) async {
        // Nothing to download for an export file that cannot be compared.
        guard (try? await exportPrint(exportFile)) != nil else { return }
        let fm = FileManager.default
        var seen = Set<String>()
        let todo = ids.filter { id in
            guard seen.insert(id).inserted, !missing.contains(id), immichPrints[id] == nil
            else { return false }
            return !fm.fileExists(atPath: printFile(id).path)
                && !fm.fileExists(atPath: Self.thumbnailFile(cache: cache, immichAssetId: id).path)
        }
        guard !todo.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for id in todo { group.addTask { _ = try? await self.download(id) } }
        }
    }

    // MARK: Feature prints

    private func printFile(_ id: String) -> URL {
        cache.appendingPathComponent("prints/\(Self.fileName(id)).print")
    }

    private func exportPrint(_ file: URL) async throws -> VNFeaturePrintObservation {
        let key = Self.exportKey(file)
        if let p = exportPrints[key] { return p }
        if let failure = failedExports[key] { throw failure }
        let url = cache.appendingPathComponent("prints/export-\(key).print")
        if let p = Self.loadPrint(url) {
            remember(&exportPrints, key, p)
            return p
        }
        exportDecodes += 1
        do {
            let image = try await MediaFrames.picture(of: file, maxPixel: Self.maxPixel)
            let p = try Self.featurePrint(image)
            Self.savePrint(p, url)
            remember(&exportPrints, key, p)
            return p
        } catch {
            // A cancelled run is not the file's fault.
            if error is CancellationError || Task.isCancelled { throw error }
            let failure = error as? VisionComparerError ?? .unreadablePicture
            failedExports[key] = failure
            throw failure
        }
    }

    private func immichPrint(_ id: String) async throws -> VNFeaturePrintObservation {
        if let p = immichPrints[id] { return p }
        let url = printFile(id)
        if let p = Self.loadPrint(url) {
            remember(&immichPrints, id, p)
            return p
        }
        let thumb = Self.thumbnailFile(cache: cache, immichAssetId: id)
        var image = (try? Data(contentsOf: thumb)).flatMap {
            MediaFrames.picture(data: $0, maxPixel: Self.maxPixel)
        }
        if image == nil {
            try? FileManager.default.removeItem(at: thumb)
            let data = try await download(id)
            image = MediaFrames.picture(data: data, maxPixel: Self.maxPixel)
        }
        guard let image else { throw VisionComparerError.unreadablePicture }
        let p = try Self.featurePrint(image)
        Self.savePrint(p, url)
        remember(&immichPrints, id, p)
        return p
    }

    private func remember(
        _ store: inout [String: VNFeaturePrintObservation], _ key: String,
        _ p: VNFeaturePrintObservation
    ) {
        if store.count >= Self.memoryLimit { store.removeAll(keepingCapacity: true) }
        store[key] = p
    }

    /// Revision 2 is pinned, so prints cached by one macOS version still compare on the next.
    static func featurePrint(_ image: CGImage) throws -> VNFeaturePrintObservation {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        guard let p = request.results?.first else { throw VisionComparerError.noFeaturePrint }
        return p
    }

    private static func loadPrint(_ url: URL) -> VNFeaturePrintObservation? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: VNFeaturePrintObservation.self, from: data)
    }

    /// A cache write that fails only costs time on the next run.
    private static func savePrint(_ p: VNFeaturePrintObservation, _ url: URL) {
        guard
            let data = try? NSKeyedArchiver.archivedData(
                withRootObject: p, requiringSecureCoding: true)
        else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: Downloads

    /// Fetches one thumbnail (at most 4 at once) and caches it. A 404 is remembered.
    private func download(_ id: String) async throws -> Data {
        if missing.contains(id) { throw VisionComparerError.thumbnailMissing }
        try await gate.acquire()
        let outcome: Result<(Data, URLResponse), Error>
        do {
            outcome = .success(
                try await session.data(
                    for: client.thumbnailRequest(id: id, size: .thumbnail), delegate: RedirectGuard.sameOrigin))
        } catch {
            outcome = .failure(error)
        }
        await gate.release()
        let (data, response) = try outcome.get()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300:
            guard MediaFrames.looksLikeImage(data) else {
                throw VisionComparerError.unreadablePicture
            }
            try? data.write(
                to: Self.thumbnailFile(cache: cache, immichAssetId: id), options: .atomic)
            return data
        case 404:
            markMissing(id)
            throw VisionComparerError.thumbnailMissing
        default:
            throw VisionComparerError.http(status)
        }
    }

    private func markMissing(_ id: String) {
        guard missing.insert(id).inserted else { return }
        if let data = try? JSONEncoder().encode(missing.sorted()) {
            try? data.write(to: cache.appendingPathComponent("missing.json"), options: .atomic)
        }
    }
}

/// Lets at most `limit` holders through at once. A cancelled waiter leaves the queue.
actor DownloadGate {
    private let limit: Int
    private var running = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(limit: Int) {
        self.limit = limit
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if running < limit {
            running += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await wait(id)
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func wait(_ id: UUID) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) -> Void in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                waiters.append((id: id, continuation: continuation))
            }
        }
    }

    /// Hands the permit to the next waiter, or frees it.
    func release() {
        if waiters.isEmpty {
            running -= 1
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancel(_ id: UUID) {
        guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: i).continuation.resume(throwing: CancellationError())
    }
}
