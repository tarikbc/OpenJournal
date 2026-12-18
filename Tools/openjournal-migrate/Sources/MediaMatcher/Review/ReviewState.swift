import AppleJournalExport
import Foundation

/// A journal photo or video the matcher was not sure about (a `review` result).
public struct PhotoQuestion: Equatable, Sendable {
    public let entryFile: String
    public let assetId: String
    public let day: String
    /// The capture time from the export sidecar, when there is one.
    public let date: Date?
    public let title: String?
    /// The export file, relative to the export root.
    public let file: String?
    public let isVideo: Bool
    /// Immich ids, best first.
    public let candidates: [String]
    public let suggested: String?
    /// How far apart the journal photo and candidate 1 were taken, for example "same second".
    public let context: String?
    /// A short reason from the matcher, in words, for example "Maybe an edited copy".
    public let hint: String?

    var key: String { Matcher.key(entryFile: entryFile, assetId: assetId) }
}

/// One screen of the review.
public struct ReviewItem: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case move(DayMove)
        case which(WhichOne)
        case photo(PhotoQuestion)
    }

    public let id: Int
    public let kind: Kind

    var isDate: Bool {
        if case .photo = kind { return false }
        return true
    }
}

public struct ReviewCounts: Equatable, Sendable, Encodable {
    public var dates: Int
    public var datesLeft: Int
    public var photos: Int
    public var photosLeft: Int

    public init(dates: Int, datesLeft: Int, photos: Int, photosLeft: Int) {
        self.dates = dates
        self.datesLeft = datesLeft
        self.photos = photos
        self.photosLeft = photosLeft
    }

    public var total: Int { dates + photos }
    public var decided: Int { total - datesLeft - photosLeft }
}

public enum ReviewError: Error, Equatable, Sendable {
    case unknownItem
    case badChoice
}

/// The review items and the choices made so far. A date item whose entries already have day answers
/// that are none of its options (written into `decisions.json` by another tool, for example a check of
/// whole runs of days) reads as `other`: it counts as answered, and a click on the page replaces it.
/// The review items and the choices made so far. Choices are strings, as the page sends them:
/// a photo takes `c0`…`c4` (a candidate), `x` with an Immich id (an asset from "Show more from
/// Immich", saved with `picked: "search"`), `none` (not in Immich) or `omit` (leave out); a
/// move takes `move` or `keep`; a which-one question takes `e0`… (the entry for the empty
/// day) or `keep` (keep all).
public struct ReviewState: Sendable {
    public let items: [ReviewItem]
    public private(set) var decisions: DecisionsFile
    let entries: [String: ExportEntry]
    /// Entry file -> the day most of its photos were taken (see `DateProposals.photoDay`).
    let photoDays: [String: String]
    /// Day -> the number of entries on it.
    let dayCounts: [String: Int]

    /// Date items first (by day), then the `review` results (by entry day, entry, asset order).
    /// A journal item is a video by the matcher's rule (`Matcher.score`): its kind is `video`, or it
    /// is third-party media whose file the probe reads as a video (`probedVideos`, keys from
    /// `probeVideos`). A Live Photo is a photo, whatever its file.
    public init(
        entries: [ExportEntry], results: [MatchResult], decisions: DecisionsFile, probedVideos: Set<String> = []
    ) {
        self.decisions = decisions
        self.entries = Dictionary(entries.map { ($0.sourceFile, $0) }, uniquingKeysWith: { a, _ in a })
        var kinds: [ReviewItem.Kind] = DateProposals.make(entries: entries, results: results).map {
            switch $0 {
            case .move(let m): return .move(m)
            case .which(let w): return .which(w)
            }
        }
        let index = MatchStore.index(results)
        var photoDays: [String: String] = [:]
        var dayCounts: [String: Int] = [:]
        for e in entries {
            photoDays[e.sourceFile] = DateProposals.photoDay(of: e, results: index)
            dayCounts[e.day, default: 0] += 1
        }
        self.photoDays = photoDays
        self.dayCounts = dayCounts
        let sorted = entries.enumerated()
            .sorted { ($0.element.day, $0.element.sourceFile, $0.offset) < ($1.element.day, $1.element.sourceFile, $1.offset) }
            .map(\.element)
        for entry in sorted {
            var seen = Set<String>()
            for asset in entry.assets {
                let key = Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)
                guard seen.insert(key).inserted, let r = index[key], r.status == .review,
                    !r.candidates.isEmpty
                else { continue }
                kinds.append(
                    .photo(
                        PhotoQuestion(
                            entryFile: entry.sourceFile, assetId: asset.id, day: entry.day,
                            date: asset.sidecar?.date, title: entry.title, file: asset.file,
                            isVideo: asset.kind == .video
                                || (asset.kind == .thirdPartyMedia && probedVideos.contains(key)),
                            candidates: Array(r.candidates.prefix(Matcher.maxReviewCandidates)),
                            suggested: r.suggested.flatMap { r.candidates.contains($0) ? $0 : nil },
                            context: Self.context(r), hint: Self.hint(r.note))))
            }
        }
        items = kinds.enumerated().map { ReviewItem(id: $0.offset, kind: $0.element) }
    }

    /// The keys of the review items' third-party media that `probe` reads as videos: the probe
    /// the matcher uses to choose the Immich type for third-party media. Other kinds are not read.
    public static func probeVideos(
        entries: [ExportEntry], results: [MatchResult], root: URL,
        probe: (URL) async throws -> MediaInfo = { try await MediaProbe.probe($0) }
    ) async -> Set<String> {
        let index = MatchStore.index(results)
        var videos = Set<String>()
        for entry in entries {
            for asset in entry.assets where asset.kind == .thirdPartyMedia {
                let key = Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)
                guard let file = asset.file, let r = index[key], r.status == .review, !r.candidates.isEmpty,
                    !videos.contains(key)
                else { continue }
                if (try? await probe(root.appendingPathComponent(file)))?.isVideo == true { videos.insert(key) }
            }
        }
        return videos
    }

    static func context(_ r: MatchResult) -> String? {
        guard let t = r.timeDiff else { return nil }
        return r.note == "shifted time" ? ReportWriter.shifted(t) : ReportWriter.apart(t)
    }

    static func hint(_ note: String?) -> String? {
        switch note {
        case "edited copy?"?: return "Maybe an edited copy (a crop or a trimmed video)."
        case "no sidecar date"?: return "The export has no capture time for this one."
        case "shifted time"?: return "The clocks differ by whole hours (a time zone)."
        case "compare failed"?, "candidates failed"?:
            return "Some pictures could not be compared. Run match again to retry."
        case "thumbnail missing"?: return "Immich has no thumbnail for a candidate."
        default: return nil
        }
    }

    // MARK: Choices

    /// The choice the decisions hold for `item`, or nil when it is open.
    public func choice(for item: Int) -> String? {
        guard items.indices.contains(item) else { return nil }
        switch items[item].kind {
        case .photo(let p):
            guard let d = decisions.media.last(where: { $0.key == p.key }) else { return nil }
            if d.kind == .omit { return "omit" }
            guard let id = d.immichAssetId else { return "none" }
            if let n = p.candidates.firstIndex(of: id) { return "c\(n)" }
            return d.kind == .review && d.picked == MediaDecision.searchPick ? "x" : nil
        case .move(let m):
            guard let d = decisions.days.last(where: { $0.entryFile == m.entryFile && $0.from == m.from })
            else { return nil }
            return d.to == m.to ? "move" : d.to == m.from ? "keep" : "other"
        case .which(let w):
            var kept = 0
            var decided = 0
            for (i, e) in w.entries.enumerated() {
                guard let d = decisions.days.last(where: { $0.entryFile == e.entryFile && $0.from == e.from })
                else { continue }
                if d.to == w.emptyDay { return "e\(i)" }
                decided += 1
                if d.to == e.from { kept += 1 }
            }
            guard decided == w.entries.count else { return nil }
            return kept == w.entries.count ? "keep" : "other"
        }
    }

    /// The Immich id of the "Show more" pick `decisions.json` holds for photo item `item`.
    public func searchPick(for item: Int) -> String? {
        guard choice(for: item) == "x", case .photo(let p) = items[item].kind else { return nil }
        return decisions.media.last { $0.key == p.key }?.immichAssetId
    }

    /// Records `choice` for `item`, replacing an earlier choice. Throws for an unknown item or
    /// a choice the item does not offer; nothing changes then. `immichAssetId` goes with `x`
    /// only: the caller checks that the page was offered it.
    public mutating func decide(item: Int, choice: String, immichAssetId: String? = nil) throws {
        guard items.indices.contains(item) else { throw ReviewError.unknownItem }
        func number(_ prefix: String, below count: Int) -> Int? {
            guard choice.hasPrefix(prefix), let n = Int(choice.dropFirst(prefix.count)),
                String(n) == choice.dropFirst(prefix.count), (0..<count).contains(n)
            else { return nil }
            return n
        }
        switch items[item].kind {
        case .photo(let p):
            let decision: MediaDecision
            if let n = number("c", below: p.candidates.count) {
                decision = MediaDecision(kind: .review, entryFile: p.entryFile, assetId: p.assetId, immichAssetId: p.candidates[n])
            } else if choice == "x" {
                guard let id = immichAssetId, !id.isEmpty else { throw ReviewError.badChoice }
                // One of the candidates is an ordinary pick.
                decision = MediaDecision(
                    kind: .review, entryFile: p.entryFile, assetId: p.assetId, immichAssetId: id,
                    picked: p.candidates.contains(id) ? nil : MediaDecision.searchPick)
            } else if choice == "none" {
                decision = MediaDecision(kind: .review, entryFile: p.entryFile, assetId: p.assetId, immichAssetId: nil)
            } else if choice == "omit" {
                decision = MediaDecision(kind: .omit, entryFile: p.entryFile, assetId: p.assetId, immichAssetId: nil)
            } else {
                throw ReviewError.badChoice
            }
            decisions.media.removeAll { $0.key == p.key }
            decisions.media.append(decision)
        case .move(let m):
            guard choice == "move" || choice == "keep" else { throw ReviewError.badChoice }
            decisions.days.removeAll { $0.entryFile == m.entryFile }
            decisions.days.append(
                DayDecision(entryFile: m.entryFile, from: m.from, to: choice == "move" ? m.to : m.from))
        case .which(let w):
            let picked = number("e", below: w.entries.count)
            guard picked != nil || choice == "keep" else { throw ReviewError.badChoice }
            let files = Set(w.entries.map(\.entryFile))
            decisions.days.removeAll { files.contains($0.entryFile) }
            for (i, e) in w.entries.enumerated() {
                decisions.days.append(
                    DayDecision(entryFile: e.entryFile, from: e.from, to: i == picked ? w.emptyDay : e.from))
            }
        }
    }

    public var counts: ReviewCounts {
        var c = ReviewCounts(dates: 0, datesLeft: 0, photos: 0, photosLeft: 0)
        for item in items {
            let open = choice(for: item.id) == nil
            if item.isDate {
                c.dates += 1
                if open { c.datesLeft += 1 }
            } else {
                c.photos += 1
                if open { c.photosLeft += 1 }
            }
        }
        return c
    }

    /// The first item without a choice, or nil when every item has one.
    public var firstOpen: Int? {
        items.first { choice(for: $0.id) == nil }?.id
    }

    func entry(_ file: String) -> ExportEntry? { entries[file] }
}
