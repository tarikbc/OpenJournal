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

    public func match(
        _ entries: [ExportEntry], exportFolder: URL,
        probe: (URL) async throws -> MediaInfo, already: [String: MatchResult]
    ) async throws -> [MatchResult] {
        var dayCache: [String: [ImmichAsset]] = [:]
        var pairCache: [String: Float] = [:]
        var scored: [Scored] = []

        for entry in entries {
            for asset in entry.assets {
                let key = Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)
                let file = asset.file.map { exportFolder.appendingPathComponent($0) }
                if let prev = already[key],
                    [.matched, .review, .unmatched].contains(prev.status)
                {
                    scored.append(
                        Scored(
                            index: scored.count, result: prev, file: file, timeDiff: nil,
                            alternatives: [], fixed: true))
                    continue
                }
                var item = try await score(
                    entry: entry, asset: asset, file: file, probe: probe,
                    dayCache: &dayCache, pairCache: &pairCache)
                item.index = scored.count
                scored.append(item)
            }
        }
        resolveClashes(&scored)
        return scored.map(\.result)
    }

    // MARK: Scoring one asset

    private func score(
        entry: ExportEntry, asset: ExportAsset, file: URL?,
        probe: (URL) async throws -> MediaInfo,
        dayCache: inout [String: [ImmichAsset]], pairCache: inout [String: Float]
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
        var seen = Set<String>()
        var candidates: [ImmichAsset] = []
        for day in days {
            let list: [ImmichAsset]
            if let cached = dayCache[day] {
                list = cached
            } else {
                list = try await source.assets(day: day)
                dayCache[day] = list
            }
            for c in list where seen.insert(c.id).inserted { candidates.append(c) }
        }

        // Filters run before any picture comparison.
        let exportDuration = info.duration
        let filtered = candidates.filter { c in
            guard !c.isTrashed, c.type == wantedType else { return false }
            guard aspectAgrees(info: info, c) else { return false }
            if wantsVideo, let a = exportDuration, let b = c.duration, abs(a - Double(b)) > 1 {
                return false
            }
            return true
        }

        func cachedDistance(_ c: ImmichAsset) async throws -> Float {
            let k = "\(file.path)\u{1F}\(c.id)"
            if let v = pairCache[k] { return v }
            let v = try await comparer.distance(exportFile: file, immichAssetId: c.id)
            pairCache[k] = v
            return v
        }
        func diff(_ c: ImmichAsset) -> TimeInterval? {
            date.map { abs(c.fileCreatedAt.timeIntervalSince($0)) }
        }
        func byDistance(_ list: [(ImmichAsset, Float)]) -> [(ImmichAsset, Float)] {
            list.enumerated().sorted {
                ($0.element.1, $0.offset) < ($1.element.1, $1.offset)
            }.map(\.element)
        }
        func clearBest(_ s: [(ImmichAsset, Float)]) -> Bool {
            guard let best = s.first, best.1 <= config.acceptDistance else { return false }
            return s.count == 1 || s[1].1 - best.1 >= Matcher.clearMargin
        }
        func review(_ s: [(ImmichAsset, Float)], limit: Float?) -> [String] {
            s.filter { limit == nil || $0.1 <= limit! }.prefix(Matcher.maxReviewCandidates)
                .map(\.0.id)
        }

        var pool = filtered
        if let date {
            let near = filtered.filter { abs($0.fileCreatedAt.timeIntervalSince(date)) <= config.timeTolerance }
            if near.count == 1 {
                let c = near[0]
                return make(
                    MatchResult(
                        entryFile: entry.sourceFile, assetId: asset.id, status: .matched,
                        immichAssetId: c.id, method: .time), timeDiff: diff(c), alt: [c.id])
            }
            if near.count > 1 {
                var s: [(ImmichAsset, Float)] = []
                for c in near { s.append((c, try await cachedDistance(c))) }
                s = byDistance(s)
                if clearBest(s) {
                    return make(
                        MatchResult(
                            entryFile: entry.sourceFile, assetId: asset.id, status: .matched,
                            immichAssetId: s[0].0.id, method: .timeAndPicture,
                            distance: s[0].1),
                        timeDiff: diff(s[0].0), alt: s.map(\.0.id))
                }
                return make(
                    MatchResult(
                        entryFile: entry.sourceFile, assetId: asset.id, status: .review,
                        candidates: review(s, limit: nil)))
            }
            pool = filtered.sorted {
                (abs($0.fileCreatedAt.timeIntervalSince(date)), $0.id)
                    < (abs($1.fileCreatedAt.timeIntervalSince(date)), $1.id)
            }
        } else {
            pool = filtered.sorted { ($0.fileCreatedAt, $0.id) < ($1.fileCreatedAt, $1.id) }
        }

        // Picture comparison against the day's candidates.
        var s: [(ImmichAsset, Float)] = []
        for c in pool.prefix(Matcher.maxPictureCandidates) {
            s.append((c, try await cachedDistance(c)))
        }
        s = byDistance(s)
        guard let best = s.first, best.1 <= config.reviewDistance else {
            return make(base(.unmatched, note: dateNote))
        }
        if clearBest(s) {
            let r = MatchResult(
                entryFile: entry.sourceFile, assetId: asset.id, status: .matched,
                immichAssetId: best.0.id, method: .picture, distance: best.1, note: dateNote)
            return make(
                r, timeDiff: diff(best.0),
                alt: review(s, limit: config.reviewDistance))
        }
        return make(
            MatchResult(
                entryFile: entry.sourceFile, assetId: asset.id, status: .review,
                candidates: review(s, limit: config.reviewDistance), note: dateNote))
    }

    private func aspectAgrees(info: MediaInfo, _ c: ImmichAsset) -> Bool {
        guard let w = c.width, let h = c.height, w > 0, h > 0, info.width > 0, info.height > 0
        else { return false }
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
            let ordered = members.sorted { a, b in
                let x = scored[a], y = scored[b]
                if x.fixed != y.fixed { return x.fixed }
                let tx = x.timeDiff ?? .infinity, ty = y.timeDiff ?? .infinity
                if tx != ty { return tx < ty }
                let dx = x.result.distance ?? .infinity, dy = y.result.distance ?? .infinity
                if dx != dy { return dx < dy }
                return x.index < y.index
            }
            let winnerHash = Matcher.sha256(scored[ordered[0]].file)
            for i in ordered.dropFirst() where !scored[i].fixed {
                if let h = winnerHash, h == Matcher.sha256(scored[i].file) { continue }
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

    private static func sha256(_ file: URL?) -> String? {
        guard let file, let data = try? Data(contentsOf: file) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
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

    /// The UTC day of `date`, plus a neighbour when `date` is within 2 hours of a day edge.
    static func daysAround(_ date: Date) -> [String] {
        let start = utc.startOfDay(for: date)
        let into = date.timeIntervalSince(start)
        var out = [formatDay(date)]
        if into < 7200, let p = utc.date(byAdding: .day, value: -1, to: start) {
            out.insert(formatDay(p), at: 0)
        }
        if into > 86400 - 7200, let n = utc.date(byAdding: .day, value: 1, to: start) {
            out.append(formatDay(n))
        }
        return out
    }
}
