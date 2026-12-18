import AppleJournalExport
import CryptoKit
import Foundation
import OpenJournalCore
import Synchronization

/// `timeShifted` and `timeShiftedAndPicture` are the time methods for a capture time stored in
/// another time zone: the Immich asset is a whole number of hours (1 to 14) away, within
/// `timeTolerance`. They are as strong as `time` and `timeAndPicture`.
public enum MatchMethod: String, Codable, Sendable {
    case time, timeAndPicture, picture, timeShifted, timeShiftedAndPicture
}
public enum MatchStatus: String, Codable, Sendable { case matched, review, unmatched, skipped }

public struct MatchResult: Codable, Sendable, Equatable {
    public let entryFile: String
    public let assetId: String
    public var status: MatchStatus
    public var immichAssetId: String?
    public var method: MatchMethod?
    public var distance: Float?
    /// Immich asset ids, best first, at most 5. For `review`: the choices. For `matched`: the
    /// other candidates the matcher saw, for a correction.
    public var candidates: [String]
    /// Short reason, never a title or text from the entry.
    public var note: String?
    /// True exactly when a rerun may change this result: a temporary comparison or candidate
    /// failure, a probe failure, or a missing export file.
    public var retry: Bool
    /// Seconds between the sidecar date and the Immich `fileCreatedAt` of `immichAssetId`
    /// (`matched`) or of the first candidate (`review`). Nil without a sidecar date.
    public var timeDiff: TimeInterval?
    /// The export file, relative to the export root (for example `Resources/<UUID>.heic`).
    public var file: String?
    /// For `review`: the candidate the report pre-selects, a clear picture-only match above
    /// `MatcherConfig.pictureReviewAbove`, or a lone time match above
    /// `MatcherConfig.loneTimeAcceptDistance`. Never an asset that another item holds.
    public var suggested: String?
    /// The Immich `localDateTime` (local wall time with a literal `Z`) of `immichAssetId`
    /// (`matched`) or of `suggested` (`review`); nil otherwise. Its first 10 characters are
    /// the photo's day in its own time zone.
    public var immichLocalDateTime: String?

    public init(
        entryFile: String, assetId: String, status: MatchStatus, immichAssetId: String? = nil,
        method: MatchMethod? = nil, distance: Float? = nil, candidates: [String] = [],
        note: String? = nil, retry: Bool = false, timeDiff: TimeInterval? = nil,
        file: String? = nil, suggested: String? = nil, immichLocalDateTime: String? = nil
    ) {
        self.entryFile = entryFile
        self.assetId = assetId
        self.status = status
        self.immichAssetId = immichAssetId
        self.method = method
        self.distance = distance
        self.candidates = candidates
        self.note = note
        self.retry = retry
        self.timeDiff = timeDiff
        self.file = file
        self.suggested = suggested
        self.immichLocalDateTime = immichLocalDateTime
    }
}

/// The thresholds of a run. Recorded in `matches.json` and `run.json`: earlier results are
/// reused only under the same values and the same `Matcher.version`.
public struct MatcherConfig: Codable, Sendable, Equatable {
    public var timeTolerance: TimeInterval = 2
    public var aspectTolerance: Double = 0.03
    // Tuned on one real journal (export copies vs Immich `.thumbnail` prints, Vision revision 2):
    // the same picture scored 0.30–0.60 (median 0.51), different pictures 0.94 and up at the 5th
    // percentile (rarely down to 0.5). A lone exact-time match is kept up to `reviewDistance`.
    public var acceptDistance: Float = 0.62
    public var reviewDistance: Float = 0.85
    /// A picture-only match (no time evidence) above this distance sits where the same picture
    /// and a different one overlap: it goes to review, with the match suggested.
    public var pictureReviewAbove: Float = 0.50
    public var dayRadius: Int = 1
    /// A lone time match (exact or shifted, one candidate) is linked automatically only up to
    /// this distance; up to `reviewDistance` it goes to review with the candidate suggested.
    /// Two wrong lone time matches in a spot check scored 0.81 and 0.84.
    public var loneTimeAcceptDistance: Float = 0.75

    public init() {}
    public init(acceptDistance: Float, reviewDistance: Float) {
        self.acceptDistance = acceptDistance
        self.reviewDistance = reviewDistance
    }
}

/// State shared by every `match` call of one run, so a run cut into chunks fetches each day
/// and compares each pair once, and a later chunk cannot take an Immich asset an earlier
/// chunk matched. Use one session with one `match` call at a time.
public final class MatchSession: Sendable {
    struct Claim: Sendable {
        let key: String
        let file: URL?
    }

    struct State: Sendable {
        var days: [String: [ImmichAsset]] = [:]
        var failedDays: Set<String> = []
        var pairs: [String: Float] = [:]
        /// Immich id -> `fileCreatedAt`, for the time difference of a result.
        var createdAt: [String: Date] = [:]
        /// Immich id -> `localDateTime`, for the photo day of a result.
        var localTimes: [String: String] = [:]
        /// Immich id -> the export assets that hold it as `matched`.
        var claims: [String: [Claim]] = [:]
        /// Export asset key -> the Immich id it holds.
        var claimed: [String: String] = [:]

        mutating func release(keys: some Sequence<String>) {
            for key in keys {
                guard let id = claimed.removeValue(forKey: key) else { continue }
                claims[id]?.removeAll { $0.key == key }
                if claims[id]?.isEmpty == true { claims[id] = nil }
            }
        }

        mutating func claim(_ id: String, key: String, file: URL?) {
            release(keys: [key])
            claims[id, default: []].append(Claim(key: key, file: file))
            claimed[key] = id
        }
    }

    let state = Mutex(State())

    public init() {}

    /// Records a result from an earlier run (for example `matches.json`), so a new match
    /// cannot take its Immich asset. `file` is the export file, for the identical-file rule.
    public func claim(_ result: MatchResult, file: URL?) {
        let key = Matcher.key(entryFile: result.entryFile, assetId: result.assetId)
        state.withLock { s in
            if result.status == .matched, let id = result.immichAssetId {
                s.claim(id, key: key, file: file)
            } else {
                s.release(keys: [key])
            }
        }
    }
}

public struct Matcher: Sendable {
    /// Bump whenever the matching rules change (filters, constants, what goes to review), so a
    /// rerun matches everything again instead of reusing results made under the old rules.
    public static let version = 4

    let source: CandidateSource
    let comparer: PictureComparer
    let config: MatcherConfig

    /// Time zones lie between UTC-12 and UTC+14, so no two clocks differ by more than this.
    static let maxZoneShiftHours = 14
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
        var key: String
        var result: MatchResult
        var file: URL?
        /// The sidecar date of the export asset.
        var date: Date?
        /// For a clash: the time gap of the match (for a shifted time, the gap left after the
        /// whole hours).
        var timeDiff: TimeInterval?
        /// Other plausible Immich ids, best first.
        var alternatives: [String]
        var fixed: Bool
    }

    /// Key of `MatchSession.State.pairs`.
    static func pairKey(_ file: URL, _ immichAssetId: String) -> String {
        "\(file.path)\u{1F}\(immichAssetId)"
    }

    /// True for `CancellationError`, or any error (such as `URLError.cancelled`) in a cancelled
    /// task. A `URLError.cancelled` while the task runs on is an ordinary failure.
    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || Task.isCancelled
    }

    /// Matches the assets of `entries`. Throws only `CancellationError`, and
    /// `ImmichRefusedError` when Immich answers 401 or 403; every other problem is recorded
    /// on the asset. `already` results are reused when `matched` or `review` and
    /// not marked `retry`, and win clashes; so do the matches that earlier calls recorded in
    /// `session`. `unmatched` results are always matched again: Immich may have the asset now.
    public func match(
        _ entries: [ExportEntry], exportFolder: URL,
        probe: (URL) async throws -> MediaInfo, already: [String: MatchResult],
        session: MatchSession = MatchSession()
    ) async throws -> [MatchResult] {
        // Moved out (not copied) for the call, and put back even when cancelled.
        var state = session.state.withLock { s in
            let taken = s
            s = MatchSession.State()
            return taken
        }
        defer { session.state.withLock { $0 = state } }
        var scored: [Scored] = []
        var keys = Set<String>()

        for entry in entries {
            for asset in entry.assets {
                try Task.checkCancellation()
                let key = Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)
                // One result per key: a later asset with the same key (a parse issue) is left out.
                guard keys.insert(key).inserted else { continue }
                let file = asset.file.map { exportFolder.appendingPathComponent($0) }
                if let prev = already[key], [.matched, .review].contains(prev.status), !prev.retry {
                    scored.append(
                        Scored(
                            index: scored.count, key: key, result: prev, file: file,
                            date: asset.sidecar?.date, timeDiff: nil, alternatives: [],
                            fixed: true))
                    continue
                }
                var item = try await score(
                    entry: entry, asset: asset, file: file, probe: probe, state: &state)
                item.index = scored.count
                item.key = key
                item.date = asset.sidecar?.date
                item.result.file = asset.file
                scored.append(item)
            }
        }
        resolveClashes(&scored, state: &state)
        // A match keeps the other candidates it saw, so a wrong match can be corrected.
        for i in scored.indices where !scored[i].fixed && scored[i].result.status == .matched {
            let id = scored[i].result.immichAssetId
            scored[i].result.candidates = Array(
                scored[i].alternatives.filter { $0 != id }.prefix(Matcher.maxReviewCandidates))
        }
        // A suggestion is pre-selected in the report: never an asset that another item holds,
        // nor one that two items of this call would get.
        var suggestions: [String: Int] = [:]
        for s in scored where !s.fixed {
            if let id = s.result.suggested { suggestions[id, default: 0] += 1 }
        }
        for i in scored.indices where !scored[i].fixed {
            guard let id = scored[i].result.suggested else { continue }
            let held = (state.claims[id] ?? []).contains { $0.key != scored[i].key }
            if held || suggestions[id, default: 0] > 1 { scored[i].result.suggested = nil }
        }
        // Time difference and picture distance of the chosen asset, or of the first candidate.
        for i in scored.indices where !scored[i].fixed {
            let r = scored[i].result
            guard r.status == .matched || r.status == .review,
                let id = r.immichAssetId ?? r.candidates.first
            else {
                scored[i].result.timeDiff = nil
                continue
            }
            scored[i].result.timeDiff = scored[i].date.flatMap { date in
                state.createdAt[id].map { abs($0.timeIntervalSince(date)) }
            }
            scored[i].result.distance =
                scored[i].file.flatMap { state.pairs[Matcher.pairKey($0, id)] }
        }
        // The local time of the linked or suggested asset, for the photo day.
        for i in scored.indices where !scored[i].fixed {
            let r = scored[i].result
            let id = r.status == .matched ? r.immichAssetId : r.status == .review ? r.suggested : nil
            scored[i].result.immichLocalDateTime = id.flatMap { state.localTimes[$0] }
        }
        return scored.map(\.result)
    }

    // MARK: Scoring one asset

    private func score(
        entry: ExportEntry, asset: ExportAsset, file: URL?,
        probe: (URL) async throws -> MediaInfo, state: inout MatchSession.State
    ) async throws -> Scored {
        func make(_ r: MatchResult, timeDiff: TimeInterval? = nil, alt: [String] = []) -> Scored {
            Scored(
                index: 0, key: "", result: r, file: file, date: nil, timeDiff: timeDiff,
                alternatives: alt, fixed: false)
        }
        func base(_ status: MatchStatus, note: String? = nil, retry: Bool = false) -> MatchResult {
            MatchResult(
                entryFile: entry.sourceFile, assetId: asset.id, status: status, note: note,
                retry: retry)
        }

        guard asset.kind.isMatchable else { return make(base(.skipped)) }
        if asset.kind == .thirdPartyMedia {
            let ext = ((asset.file ?? "") as NSString).pathExtension.lowercased()
            guard Matcher.imageExtensions.contains(ext) || Matcher.videoExtensions.contains(ext)
            else { return make(base(.skipped)) }
        }
        // The file can come back, so a rerun tries again.
        guard let file, FileManager.default.fileExists(atPath: file.path) else {
            return make(base(.unmatched, note: "missing file", retry: true))
        }
        let info: MediaInfo
        do {
            info = try await probe(file)
        } catch {
            if Matcher.isCancellation(error) { throw CancellationError() }
            return make(base(.unmatched, note: "probe failed: \(error)", retry: true))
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
        // A failed fetch or comparison means this asset is never auto-matched. `failure` may
        // pass (a rerun tries again); a missing Immich thumbnail stays missing.
        var failure: String?
        var noThumbnail = false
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
                } catch {
                    if Matcher.isCancellation(error) { throw CancellationError() }
                    if ImmichRefusedError.matches(error) { throw ImmichRefusedError() }
                    state.failedDays.insert(day)
                    failure = "candidates failed"
                    continue
                }
            }
            for c in list where seen.insert(c.id).inserted {
                candidates.append(c)
                state.createdAt[c.id] = c.fileCreatedAt
                state.localTimes[c.id] = c.localDateTime
                if day == entry.day { onEntryDay.insert(c.id) }
            }
        }

        // Filters run before any picture comparison. Unknown size or duration passes.
        let motionParts = Set(candidates.compactMap(\.livePhotoVideoId))
        let exportDuration = info.duration
        let typeOnly = candidates.filter { c in
            guard !c.isTrashed, c.type == wantedType else { return false }
            if c.type == .video, motionParts.contains(c.id) { return false }
            return true
        }
        /// Shape and length: an edited copy (a crop, a trimmed video) fails these.
        func shapeAgrees(_ c: ImmichAsset) -> Bool {
            guard aspectAgrees(info: info, c) else { return false }
            if wantsVideo, let a = exportDuration, a > 0, let b = c.durationSeconds, b > 0,
                abs(a - b) > 1
            {
                return false
            }
            return true
        }
        let filtered = typeOnly.filter(shapeAgrees)

        /// Candidates whose comparison failed, in the order tried. They stay reviewable.
        var failed: [String] = []
        func pairKey(_ c: ImmichAsset) -> String { Matcher.pairKey(file, c.id) }
        func cachedDistance(_ c: ImmichAsset) async throws -> Float? {
            let k = pairKey(c)
            if let v = state.pairs[k] { return v }
            do {
                let v = try await comparer.distance(exportFile: file, immichAssetId: c.id)
                state.pairs[k] = v
                return v
            } catch {
                if Matcher.isCancellation(error) { throw CancellationError() }
                if ImmichRefusedError.matches(error) { throw ImmichRefusedError() }
                if case .thumbnailMissing? = error as? VisionComparerError {
                    noThumbnail = true
                } else {
                    failure = "compare failed"
                }
                if !failed.contains(c.id) { failed.append(c.id) }
                return nil
            }
        }
        func scoreAll(_ list: [ImmichAsset]) async throws -> [(ImmichAsset, Float)] {
            let todo = list.filter { state.pairs[pairKey($0)] == nil }.map(\.id)
            if todo.count > 1 { await comparer.prepare(exportFile: file, immichAssetIds: todo) }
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
        /// Scored ids within `limit`, best first, then the failed ones.
        func plausible(_ s: [(ImmichAsset, Float)], limit: Float?) -> [String] {
            var ids = s.filter { limit == nil || $0.1 <= limit! }.map(\.0.id)
            for id in failed where !ids.contains(id) { ids.append(id) }
            return ids
        }
        func review(_ s: [(ImmichAsset, Float)], limit: Float?) -> [String] {
            Array(plausible(s, limit: limit).prefix(Matcher.maxReviewCandidates))
        }
        func reviewOrUnmatched(_ ids: [String], note: String? = nil) -> Scored {
            make(
                MatchResult(
                    entryFile: entry.sourceFile, assetId: asset.id,
                    status: ids.isEmpty ? .unmatched : .review, candidates: ids, note: note))
        }
        /// A result with a failure is never `matched`.
        func finish(_ item: Scored) -> Scored {
            guard failure != nil || noThumbnail else { return item }
            var out = item
            if out.result.status == .matched {
                out.result.status = .review
                out.result.candidates = Array(item.alternatives.prefix(Matcher.maxReviewCandidates))
                out.result.immichAssetId = nil
                out.result.method = nil
                out.result.distance = nil
                if out.result.candidates.isEmpty { out.result.status = .unmatched }
            }
            out.result.note = failure ?? "thumbnail missing"
            out.result.retry = failure != nil
            out.result.suggested = nil
            return out
        }

        func merged(_ a: [String], _ b: [String]) -> [String] {
            a + b.filter { !a.contains($0) }
        }

        var pool = filtered
        if let date {
            // Time candidates come from the type-only list, so an edited copy's original
            // (a crop, a trimmed video) is still found at its second.
            var nearAll = typeOnly.filter {
                abs($0.fileCreatedAt.timeIntervalSince(date)) <= config.timeTolerance
            }
            /// The gap left after whole hours (1 to 14, either sign), or nil when it is not within
            /// `timeTolerance`: a capture time stored in another time zone.
            func shiftGap(_ c: ImmichAsset) -> TimeInterval? {
                let d = c.fileCreatedAt.timeIntervalSince(date)
                let hours = (d / 3600).rounded()
                guard abs(hours) >= 1, abs(hours) <= Double(Matcher.maxZoneShiftHours) else {
                    return nil
                }
                let gap = abs(d - hours * 3600)
                return gap <= config.timeTolerance ? gap : nil
            }
            // An exact time always wins; only without one are shifted times candidates.
            let shifted = nearAll.isEmpty
            if shifted { nearAll = typeOnly.filter { shiftGap($0) != nil } }
            func gap(_ c: ImmichAsset) -> TimeInterval? { shifted ? shiftGap(c) : diff(c) }
            let near = nearAll.filter(shapeAgrees)
            let edited = nearAll.filter { !shapeAgrees($0) }.map(\.id)
            if near.count == 1 {
                let c = near[0]
                let s = try await scoreAll([c])
                // A failed comparison leaves the time match for review, never trusted alone.
                guard let d = s.first?.1 else {
                    return finish(reviewOrUnmatched(merged([c.id], edited)))
                }
                if d <= min(config.loneTimeAcceptDistance, config.reviewDistance) {
                    return finish(
                        make(
                            MatchResult(
                                entryFile: entry.sourceFile, assetId: asset.id,
                                status: .matched, immichAssetId: c.id,
                                method: shifted ? .timeShifted : .time, distance: d),
                            timeDiff: gap(c), alt: merged([c.id], edited)))
                }
                let note: String? = shifted ? "shifted time" : nil
                if d <= config.reviewDistance {
                    // Where a lone time match can be wrong: review, with it suggested.
                    var item = reviewOrUnmatched(merged([c.id], edited), note: note)
                    item.result.suggested = c.id
                    return finish(item)
                }
                return finish(reviewOrUnmatched(merged([c.id], edited), note: note))
            }
            if near.count > 1 {
                let s = try await scoreAll(near)
                if clearBest(s) {
                    return finish(
                        make(
                            MatchResult(
                                entryFile: entry.sourceFile, assetId: asset.id,
                                status: .matched, immichAssetId: s[0].0.id,
                                method: shifted ? .timeShiftedAndPicture : .timeAndPicture,
                                distance: s[0].1),
                            timeDiff: gap(s[0].0),
                            alt: merged(plausible(s, limit: nil), edited)))
                }
                let ids = merged(review(s, limit: nil), edited)
                return finish(reviewOrUnmatched(Array(ids.prefix(Matcher.maxReviewCandidates))))
            }
            pool = filtered.sorted {
                (abs($0.fileCreatedAt.timeIntervalSince(date)), $0.id)
                    < (abs($1.fileCreatedAt.timeIntervalSince(date)), $1.id)
            }
            if !edited.isEmpty {
                // Only an edited copy at the same second: never automatic. Review with the
                // time candidates first (closest picture first), then the picture candidates.
                let e = try await scoreAll(typeOnly.filter { edited.contains($0.id) })
                let first = merged(e.map(\.0.id), edited)
                let s = try await scoreAll(Array(pool.prefix(Matcher.maxPictureCandidates)))
                let ids = merged(first, plausible(s, limit: config.reviewDistance))
                return finish(
                    reviewOrUnmatched(
                        Array(ids.prefix(Matcher.maxReviewCandidates)), note: "edited copy?"))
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
        if clearBest(s) {
            let best = s[0]
            if best.1 > config.pictureReviewAbove {
                // Where the same picture and a different one overlap: never automatic.
                var item = reviewOrUnmatched(
                    review(s, limit: config.reviewDistance), note: dateNote)
                item.result.suggested = best.0.id
                return finish(item)
            }
            let r = MatchResult(
                entryFile: entry.sourceFile, assetId: asset.id, status: .matched,
                immichAssetId: best.0.id, method: .picture, distance: best.1, note: dateNote)
            return finish(
                make(r, timeDiff: diff(best.0), alt: plausible(s, limit: config.reviewDistance)))
        }
        return finish(reviewOrUnmatched(review(s, limit: config.reviewDistance), note: dateNote))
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

    /// Within the batch, the closest match keeps a contested Immich asset. Results reused from
    /// `already` and matches that earlier calls claimed always keep theirs. A loser goes to
    /// review, unless its file is byte-identical to a keeper's.
    private func resolveClashes(_ scored: inout [Scored], state: inout MatchSession.State) {
        let batchKeys = Set(scored.map(\.key))
        var hashes: [URL: String?] = [:]
        func hash(_ file: URL?) -> String? {
            guard let file else { return nil }
            if let h = hashes[file] { return h }
            let h = Matcher.sha256(file)
            hashes[file] = h
            return h
        }

        var groups: [String: [Int]] = [:]
        for (i, s) in scored.enumerated() where s.result.status == .matched {
            if let id = s.result.immichAssetId { groups[id, default: []].append(i) }
        }
        for (assetId, members) in groups {
            let external = (state.claims[assetId] ?? []).filter { !batchKeys.contains($0.key) }
            guard members.count > 1 || !external.isEmpty else { continue }
            /// An exact time beats a shifted one, which beats a picture; then the time gap, then
            /// the picture distance.
            func key(_ i: Int) -> (Int, Double, Float) {
                let rank: Int
                switch scored[i].result.method {
                case .time?, .timeAndPicture?: rank = 0
                case .timeShifted?, .timeShiftedAndPicture?: rank = 1
                default: rank = 2
                }
                return (
                    rank, scored[i].timeDiff ?? .infinity, scored[i].result.distance ?? .infinity
                )
            }
            let fixed = members.filter { scored[$0].fixed }
            var keepers: [Int]
            if !fixed.isEmpty || !external.isEmpty {
                keepers = fixed
            } else {
                let best = members.map(key).min { $0 < $1 }!
                let tied = members.filter { key($0) == best }
                let tiedHashes = Set(tied.map { hash(scored[$0].file) })
                // A full tie shares the asset only when the files are identical.
                keepers =
                    (tied.count == 1 || (tiedHashes.count == 1 && tiedHashes.first! != nil))
                    ? tied : []
            }
            var keeperHashes = Set(keepers.compactMap { hash(scored[$0].file) })
            for claim in external { if let h = hash(claim.file) { keeperHashes.insert(h) } }
            for i in members where !scored[i].fixed && !keepers.contains(i) {
                if let h = hash(scored[i].file), keeperHashes.contains(h) { continue }
                var remaining = scored[i].alternatives.filter { $0 != assetId }
                if remaining.isEmpty { remaining = [assetId] }
                scored[i].result.status = .review
                scored[i].result.immichAssetId = nil
                scored[i].result.method = nil
                scored[i].result.distance = nil
                scored[i].result.candidates = Array(remaining.prefix(Matcher.maxReviewCandidates))
            }
        }

        state.release(keys: batchKeys)
        for s in scored where s.result.status == .matched {
            if let id = s.result.immichAssetId { state.claim(id, key: s.key, file: s.file) }
        }
    }

    /// Streams the file, so large videos never load into memory at once.
    static func sha256(_ file: URL?) -> String? {
        guard let file, let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        return sha256(reading: { try handle.read(upToCount: 1 << 20) })
    }

    /// Nil when a read fails part way: a partial hash could equal another file's.
    static func sha256(reading next: () throws -> Data?) -> String? {
        var hasher = SHA256()
        do {
            while let chunk = try next(), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            return nil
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

extension ImmichAsset {
    /// Immich returns video length in milliseconds. The export probe reports seconds.
    var durationSeconds: Double? { duration.map { Double($0) / 1000 } }
}
