import AppleJournalExport
import CryptoKit
import Foundation
import OpenJournalCore

public enum MatchMethod: String, Codable, Sendable { case time, timeAndPicture, picture }
public enum MatchStatus: String, Codable, Sendable { case matched, review, unmatched, skipped }

public struct MatchResult: Codable, Sendable, Equatable {
    public let entryFile: String
    public let assetId: String
    public var status: MatchStatus
    public var immichAssetId: String?
    public var method: MatchMethod?
    public var distance: Float?
    /// For `review`: Immich asset ids, best first, at most 5.
    public var candidates: [String]
    /// Short reason, never a title or text from the entry.
    public var note: String?

    public init(
        entryFile: String, assetId: String, status: MatchStatus, immichAssetId: String? = nil,
        method: MatchMethod? = nil, distance: Float? = nil, candidates: [String] = [],
        note: String? = nil
    ) {
        self.entryFile = entryFile
        self.assetId = assetId
        self.status = status
        self.immichAssetId = immichAssetId
        self.method = method
        self.distance = distance
        self.candidates = candidates
        self.note = note
    }
}

public struct MatcherConfig: Sendable {
    public var timeTolerance: TimeInterval = 2
    public var aspectTolerance: Double = 0.03
    public var acceptDistance: Float = 0.35
    public var reviewDistance: Float = 0.6
    public var dayRadius: Int = 1

    public init() {}
    public init(acceptDistance: Float, reviewDistance: Float) {
        self.acceptDistance = acceptDistance
        self.reviewDistance = reviewDistance
    }
}

public struct Matcher: Sendable {
    let source: CandidateSource
    let comparer: PictureComparer
    let config: MatcherConfig

    static let maxPictureCandidates = 300
    static let maxReviewCandidates = 5
    static let clearMargin: Float = 0.05
    static let imageExtensions: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "png", "gif", "tif", "tiff", "webp", "dng", "bmp",
    ]
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]

    public init(source: CandidateSource, comparer: PictureComparer, config: MatcherConfig) {
        self.source = source
        self.comparer = comparer
        self.config = config
    }

    /// Key of the `already` dictionary for one export asset.
    public static func key(entryFile: String, assetId: String) -> String {
        "\(entryFile)|\(assetId)"
    }

    private struct Scored {
        var index: Int
        var result: MatchResult
        var file: URL?
        var timeDiff: TimeInterval?
        /// Other plausible Immich ids, best first.
        var alternatives: [String]
        var fixed: Bool
    }

    /// Caches shared by all assets of one run.
    private struct RunState {
        var days: [String: [ImmichAsset]] = [:]
        var failedDays: Set<String> = []
        var pairs: [String: Float] = [:]
    }

    static let retryNotes = ["probe failed", "compare failed", "candidates failed"]

    private static func isRetry(_ r: MatchResult) -> Bool {
        guard let n = r.note else { return false }
        return retryNotes.contains { n.hasPrefix($0) }
    }

    public func match(
        _ entries: [ExportEntry], exportFolder: URL,
        probe: (URL) async throws -> MediaInfo, already: [String: MatchResult],
        onResult: (@Sendable (MatchResult) async -> Void)? = nil
    ) async throws -> [MatchResult] {
        var state = RunState()
        var scored: [Scored] = []

        for entry in entries {
            for asset in entry.assets {
                let key = Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)
                let file = asset.file.map { exportFolder.appendingPathComponent($0) }
                if let prev = already[key],
                    [.matched, .review, .unmatched].contains(prev.status), !Matcher.isRetry(prev)
                {
                    scored.append(
                        Scored(
                            index: scored.count, result: prev, file: file, timeDiff: nil,
                            alternatives: [], fixed: true))
                    continue
                }
                var item = try await score(
                    entry: entry, asset: asset, file: file, probe: probe, state: &state)
                item.index = scored.count
                scored.append(item)
            }
        }
        resolveClashes(&scored)
        let results = scored.map(\.result)
        if let onResult { for r in results { await onResult(r) } }
        return results
    }

    // MARK: Scoring one asset

    private func score(
        entry: ExportEntry, asset: ExportAsset, file: URL?,
        probe: (URL) async throws -> MediaInfo, state: inout RunState
    ) async throws -> Scored {
        func make(_ r: MatchResult, timeDiff: TimeInterval? = nil, alt: [String] = []) -> Scored {
            Scored(
                index: 0, result: r, file: file, timeDiff: timeDiff, alternatives: alt,
                fixed: false)
        }
        func base(_ status: MatchStatus, note: String? = nil) -> MatchResult {
            MatchResult(
                entryFile: entry.sourceFile, assetId: asset.id, status: status, note: note)
        }

        guard asset.kind.isMatchable else { return make(base(.skipped)) }
        if asset.kind == .thirdPartyMedia {
            let ext = ((asset.file ?? "") as NSString).pathExtension.lowercased()
            guard Matcher.imageExtensions.contains(ext) || Matcher.videoExtensions.contains(ext)
            else { return make(base(.skipped)) }
        }
        guard let file, FileManager.default.fileExists(atPath: file.path) else {
            return make(base(.unmatched, note: "missing file"))
        }
        let info: MediaInfo
        do {
            info = try await probe(file)
        } catch {
            return make(base(.unmatched, note: "probe failed: \(error)"))
        }
        let wantsVideo = asset.kind == .video || (asset.kind == .thirdPartyMedia && info.isVideo)
        let wantedType: ImmichAssetType = wantsVideo ? .video : .image
        let date = asset.sidecar?.date
        let dateNote: String? = date == nil ? "no sidecar date" : nil

        // Candidate days.
        var days: [String] = []
        if let date {
            days = Matcher.daysAround(date)
        } else if let d = Matcher.parseDay(entry.day) {
            for offset in -config.dayRadius...config.dayRadius {
                if let shifted = Matcher.utc.date(byAdding: .day, value: offset, to: d) {
                    days.append(Matcher.formatDay(shifted))
                }
            }
        }
        // A failed fetch or comparison means this asset is never auto-matched.
        var failure: String?
        var seen = Set<String>()
        var candidates: [ImmichAsset] = []
        var onEntryDay = Set<String>()
        for day in days {
            var list: [ImmichAsset]
            if let cached = state.days[day] {
                list = cached
            } else if state.failedDays.contains(day) {
                failure = "candidates failed"
                continue
            } else {
                do {
                    list = try await source.assets(day: day)
                    state.days[day] = list
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    state.failedDays.insert(day)
                    failure = "candidates failed"
                    continue
                }
            }
            for c in list where seen.insert(c.id).inserted {
                candidates.append(c)
                if day == entry.day { onEntryDay.insert(c.id) }
            }
        }

        // Filters run before any picture comparison. Unknown size or duration passes.
        let motionParts = Set(candidates.compactMap(\.livePhotoVideoId))
        let exportDuration = info.duration
        let filtered = candidates.filter { c in
            guard !c.isTrashed, c.type == wantedType else { return false }
            if c.type == .video, motionParts.contains(c.id) { return false }
            guard aspectAgrees(info: info, c) else { return false }
            if wantsVideo, let a = exportDuration, a > 0, let b = c.duration, b > 0,
                abs(a - Double(b)) > 1
            {
                return false
            }
            return true
        }

        func cachedDistance(_ c: ImmichAsset) async throws -> Float? {
            let k = "\(file.path)\u{1F}\(c.id)"
            if let v = state.pairs[k] { return v }
            do {
                let v = try await comparer.distance(exportFile: file, immichAssetId: c.id)
                state.pairs[k] = v
                return v
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failure = "compare failed"
                return nil
            }
        }
        func scoreAll(_ list: [ImmichAsset]) async throws -> [(ImmichAsset, Float)] {
            var s: [(ImmichAsset, Float)] = []
            for c in list { if let d = try await cachedDistance(c) { s.append((c, d)) } }
            return s.enumerated().sorted {
                ($0.element.1, $0.offset) < ($1.element.1, $1.offset)
            }.map(\.element)
        }
        func diff(_ c: ImmichAsset) -> TimeInterval? {
            date.map { abs(c.fileCreatedAt.timeIntervalSince($0)) }
        }
        func clearBest(_ s: [(ImmichAsset, Float)]) -> Bool {
            guard let best = s.first, best.1 <= config.acceptDistance else { return false }
            return s.count == 1 || s[1].1 - best.1 >= Matcher.clearMargin
        }
        func review(_ s: [(ImmichAsset, Float)], limit: Float?) -> [String] {
            s.filter { limit == nil || $0.1 <= limit! }.prefix(Matcher.maxReviewCandidates)
                .map(\.0.id)
        }
        /// A result with a failure is never `matched`.
        func finish(_ item: Scored) -> Scored {
            guard let failure else { return item }
            var out = item
            if out.result.status == .matched {
                out.result.status = .review
                out.result.candidates = Array(item.alternatives.prefix(Matcher.maxReviewCandidates))
                out.result.immichAssetId = nil
                out.result.method = nil
                out.result.distance = nil
                if out.result.candidates.isEmpty { out.result.status = .unmatched }
            }
            out.result.note = failure
            return out
        }

        var pool = filtered
        if let date {
            let near = filtered.filter {
                abs($0.fileCreatedAt.timeIntervalSince(date)) <= config.timeTolerance
            }
            if near.count == 1 {
                let c = near[0]
                let s = try await scoreAll([c])
                guard let d = s.first?.1 else {
                    return finish(make(base(.unmatched), timeDiff: diff(c), alt: []))
                }
                if d <= config.reviewDistance {
                    return finish(
                        make(
                            MatchResult(
                                entryFile: entry.sourceFile, assetId: asset.id,
                                status: .matched, immichAssetId: c.id, method: .time,
                                distance: d), timeDiff: diff(c), alt: [c.id]))
                }
                return finish(
                    make(
                        MatchResult(
                            entryFile: entry.sourceFile, assetId: asset.id, status: .review,
                            candidates: [c.id])))
            }
            if near.count > 1 {
                let s = try await scoreAll(near)
                if clearBest(s) {
                    return finish(
                        make(
                            MatchResult(
                                entryFile: entry.sourceFile, assetId: asset.id,
                                status: .matched, immichAssetId: s[0].0.id,
                                method: .timeAndPicture, distance: s[0].1),
                            timeDiff: diff(s[0].0), alt: s.map(\.0.id)))
                }
                let ids = review(s, limit: nil)
                return finish(
                    make(
                        MatchResult(
                            entryFile: entry.sourceFile, assetId: asset.id,
                            status: ids.isEmpty ? .unmatched : .review, candidates: ids)))
            }
            pool = filtered.sorted {
                (abs($0.fileCreatedAt.timeIntervalSince(date)), $0.id)
                    < (abs($1.fileCreatedAt.timeIntervalSince(date)), $1.id)
            }
        } else {
            // The entry day first, then its neighbours.
            pool = filtered.sorted {
                let a = onEntryDay.contains($0.id) ? 0 : 1
                let b = onEntryDay.contains($1.id) ? 0 : 1
                return (a, $0.fileCreatedAt, $0.id) < (b, $1.fileCreatedAt, $1.id)
            }
        }

        // Picture comparison against the day's candidates.
        let s = try await scoreAll(Array(pool.prefix(Matcher.maxPictureCandidates)))
        guard let best = s.first, best.1 <= config.reviewDistance else {
            return finish(make(base(.unmatched, note: dateNote)))
        }
        if clearBest(s) {
            let r = MatchResult(
                entryFile: entry.sourceFile, assetId: asset.id, status: .matched,
                immichAssetId: best.0.id, method: .picture, distance: best.1, note: dateNote)
            return finish(
                make(r, timeDiff: diff(best.0), alt: review(s, limit: config.reviewDistance)))
        }
        return finish(
            make(
                MatchResult(
                    entryFile: entry.sourceFile, assetId: asset.id, status: .review,
                    candidates: review(s, limit: config.reviewDistance), note: dateNote)))
    }

    /// Unknown (nil or 0) width or height passes the filter.
    private func aspectAgrees(info: MediaInfo, _ c: ImmichAsset) -> Bool {
        guard let w = c.width, let h = c.height, w > 0, h > 0, info.width > 0, info.height > 0
        else { return true }
        let a = Double(info.width) / Double(info.height)
        let b = Double(w) / Double(h)
        func close(_ x: Double, _ y: Double) -> Bool { abs(x - y) / y <= config.aspectTolerance }
        return close(a, b) || close(a, 1 / b)
    }

    // MARK: One Immich asset, one export asset

    private func resolveClashes(_ scored: inout [Scored]) {
        var groups: [String: [Int]] = [:]
        for (i, s) in scored.enumerated() where s.result.status == .matched {
            if let id = s.result.immichAssetId { groups[id, default: []].append(i) }
        }
        for (assetId, members) in groups where members.count > 1 {
            func key(_ i: Int) -> (Double, Float) {
                (scored[i].timeDiff ?? .infinity, scored[i].result.distance ?? .infinity)
            }
            let fixed = members.filter { scored[$0].fixed }
            var keepers: [Int]
            if !fixed.isEmpty {
                keepers = fixed
            } else {
                let best = members.map(key).min { $0 < $1 }!
                let tied = members.filter { key($0) == best }
                let hashes = Set(tied.map { Matcher.sha256(scored[$0].file) })
                // A full tie shares the asset only when the files are identical.
                keepers = (tied.count == 1 || (hashes.count == 1 && hashes.first! != nil)) ? tied : []
            }
            let keeperHashes = Set(keepers.compactMap { Matcher.sha256(scored[$0].file) })
            for i in members where !scored[i].fixed && !keepers.contains(i) {
                if let h = Matcher.sha256(scored[i].file), keeperHashes.contains(h) { continue }
                var remaining = scored[i].alternatives.filter { $0 != assetId }
                if remaining.isEmpty { remaining = [assetId] }
                scored[i].result.status = .review
                scored[i].result.immichAssetId = nil
                scored[i].result.method = nil
                scored[i].result.distance = nil
                scored[i].result.candidates = Array(remaining.prefix(Matcher.maxReviewCandidates))
            }
        }
    }

    /// Streams the file, so large videos never load into memory at once.
    private static func sha256(_ file: URL?) -> String? {
        guard let file, let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Days (UTC)

    private static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private static func formatDay(_ d: Date) -> String {
        let p = utc.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", p.year!, p.month!, p.day!)
    }

    private static func parseDay(_ s: String) -> Date? {
        let parts = s.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return utc.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// Immich filters by local day, so the UTC day of `date` and both neighbours are fetched.
    static func daysAround(_ date: Date) -> [String] {
        let start = utc.startOfDay(for: date)
        return [-1, 0, 1].compactMap { utc.date(byAdding: .day, value: $0, to: start) }
            .map(formatDay)
    }
}
