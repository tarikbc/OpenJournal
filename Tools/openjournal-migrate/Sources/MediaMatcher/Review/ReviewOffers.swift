import Foundation
import OpenJournalCore

/// The Immich assets the review page was given, by number (`img/i/<n>`, `vid/i/<n>`), and
/// "Show more from Immich": more assets of a photo item's type (photo or video) taken near its
/// capture time. The server serves and plays only these numbers, and takes an extra pick for
/// an item only when a "more" answer for that item offered it (kept in memory for the review).
actor ReviewOffers {
    static let pageSize = 20
    /// The first search: within this many seconds of the capture time.
    static let near: TimeInterval = 3 * 3600

    /// One extra candidate as the page receives it.
    struct Found: Encodable, Sendable, Equatable {
        /// Its picture number.
        let n: Int
        /// The Immich id, which the page sends back to pick it.
        let id: String
        let video: Bool
        /// How far from the journal photo it was taken ("12 min earlier"), or its local time.
        let label: String
        /// True for the extra pick `decisions.json` holds for the item.
        var picked: Bool?
    }

    /// `{"candidates": [...], "title": "Within 3 hours", "more": true}`.
    struct Page: Encodable, Sendable, Equatable {
        let candidates: [Found]
        /// What this page searched, for the page to show.
        let title: String
        /// True when another "Show more" finds more.
        let more: Bool
    }

    enum Failure: Error, Equatable {
        case unknownItem, badOffset
        /// No API key: nothing to search with.
        case unavailable
        /// Immich refused the key (401, 403).
        case refused
        /// Immich could not be reached or failed.
        case immich
    }

    /// The search of one item, best first: `near` then `rest`, never mixed in one page.
    struct Ranked: Sendable, Equatable {
        var near: [ImmichAsset]
        var rest: [ImmichAsset]
        var nearTitle: String
        var restTitle: String
    }

    let source: CandidateSource?
    private let questions: [Int: PhotoQuestion]
    private var ids: [String]
    private var index: [String: Int] = [:]
    private var videos: [Bool]
    private var ranked: [Int: Ranked] = [:]
    private var offered: [Int: Set<String>] = [:]

    /// `source` is nil without an API key: then there is no "more".
    init(catalog: ReviewCatalog, state: ReviewState, source: CandidateSource?) {
        self.source = source
        ids = catalog.immichIds
        videos = catalog.immichVideos
        for (n, id) in ids.enumerated() where index[id] == nil { index[id] = n }
        var questions: [Int: PhotoQuestion] = [:]
        for item in state.items {
            if case .photo(let p) = item.kind { questions[item.id] = p }
        }
        self.questions = questions
    }

    nonisolated var canSearch: Bool { source != nil }

    /// The Immich id of picture number `n`, and whether it is a video.
    func asset(_ n: Int) -> (id: String, video: Bool)? {
        ids.indices.contains(n) ? (ids[n], videos[n]) : nil
    }

    /// True when a "more" answer for `item` offered `id`.
    func isOffered(item: Int, id: String) -> Bool {
        offered[item]?.contains(id) == true
    }

    /// The next page of up to 20 extra candidates for photo item `item`, after the first
    /// `offset` (the number the page already has). The first pages are within 3 hours of the
    /// capture time (without a capture time: the entry's day); then the whole local days around
    /// it. `pick`: the extra pick saved for the item, marked `picked`.
    func more(item: Int, offset: Int, pick: String?) async throws(Failure) -> Page {
        guard let q = questions[item] else { throw .unknownItem }
        guard let source else { throw .unavailable }
        let r: Ranked
        if let cached = ranked[item] {
            r = cached
        } else {
            let assets = try await Self.fetch(Self.days(q), from: source)
            r = ranked[item] ?? Self.rank(q, assets)
            ranked[item] = r
        }
        guard offset >= 0, offset <= r.near.count + r.rest.count else { throw .badOffset }
        let slice: ArraySlice<ImmichAsset>
        let title: String
        if offset < r.near.count {
            slice = r.near[offset..<min(offset + Self.pageSize, r.near.count)]
            title = r.nearTitle
        } else {
            let o = offset - r.near.count
            slice = r.rest[o..<min(o + Self.pageSize, r.rest.count)]
            title = r.restTitle
        }
        var found: [Found] = []
        for a in slice {
            let video = a.type == .video
            let n: Int
            if let known = index[a.id] {
                n = known
                videos[n] = video
            } else {
                ids.append(a.id)
                videos.append(video)
                n = ids.count - 1
                index[a.id] = n
            }
            offered[item, default: []].insert(a.id)
            found.append(Found(n: n, id: a.id, video: video, label: Self.label(q, a), picked: a.id == pick ? true : nil))
        }
        return Page(candidates: found, title: title, more: offset + slice.count < r.near.count + r.rest.count)
    }

    // MARK: Search

    /// The local days to ask Immich for: the entry's day and both neighbours, and with a capture
    /// time also the days the matcher fetches around it (its UTC day and both neighbours).
    static func days(_ q: PhotoQuestion) -> [String] {
        var days: [String] = []
        if let date = q.date { days = Matcher.daysAround(date) }
        if Days.parse(q.day) != nil {
            for k in -1...1 { days.append(Days.shift(q.day, by: k)) }
        }
        var seen = Set<String>()
        return days.filter { seen.insert($0).inserted }.sorted()
    }

    private static func fetch(_ days: [String], from source: CandidateSource) async throws(Failure) -> [ImmichAsset] {
        do {
            return try await withThrowingTaskGroup(of: (Int, [ImmichAsset]).self) { group in
                for (i, day) in days.enumerated() {
                    group.addTask { (i, try await source.assets(day: day)) }
                }
                var lists = [[ImmichAsset]](repeating: [], count: days.count)
                for try await (i, list) in group { lists[i] = list }
                return lists.flatMap { $0 }
            }
        } catch ImmichError.unauthorized, ImmichError.forbidden {
            throw .refused
        } catch {
            throw .immich
        }
    }

    /// Assets of the item's type, without the candidates it already shows, trashed assets and
    /// the video parts of live photos. With a capture time: nearest first, `near` within 3 hours.
    /// Without: `near` the entry's day (in time order), then the days around it, nearest first.
    static func rank(_ q: PhotoQuestion, _ assets: [ImmichAsset]) -> Ranked {
        let wanted: ImmichAssetType = q.isVideo ? .video : .image
        let motion = Set(assets.compactMap(\.livePhotoVideoId))
        var seen = Set(q.candidates)
        let usable = assets.filter { a in
            !a.isTrashed && a.type == wanted && !(a.type == .video && motion.contains(a.id))
                && seen.insert(a.id).inserted
        }
        if let date = q.date {
            func gap(_ a: ImmichAsset) -> TimeInterval { abs(a.fileCreatedAt.timeIntervalSince(date)) }
            let sorted = usable.sorted { (gap($0), $0.id) < (gap($1), $1.id) }
            return Ranked(
                near: sorted.filter { gap($0) <= near }, rest: sorted.filter { gap($0) > near },
                nearTitle: "Within 3 hours", restTitle: "The whole day, ±1 day")
        }
        let onDay = usable.filter { $0.localDateTime.prefix(10) == q.day }
            .sorted { ($0.localDateTime, $0.id) < ($1.localDateTime, $1.id) }
        let noon = Days.parse(q.day)?.addingTimeInterval(12 * 3600)
        func gap(_ a: ImmichAsset) -> TimeInterval {
            guard let noon, let t = Days.wallClock(a.localDateTime) else { return .infinity }
            return abs(t.timeIntervalSince(noon))
        }
        let around = usable.filter { $0.localDateTime.prefix(10) != q.day }
            .sorted { (gap($0), $0.id) < (gap($1), $1.id) }
        return Ranked(
            near: onDay, rest: around, nearTitle: "On \(Days.short(q.day))", restTitle: "The day before and after")
    }

    /// "12 min earlier" (than the journal photo), "same second"; without a capture time, the
    /// asset's own local day and time ("Tue, Mar 3 · 14:05").
    static func label(_ q: PhotoQuestion, _ a: ImmichAsset) -> String {
        guard let date = q.date else {
            let day = String(a.localDateTime.prefix(10))
            let time = a.localDateTime.dropFirst(11).prefix(5)
            return time.count == 5 ? "\(Days.short(day)) · \(time)" : Days.short(day)
        }
        return apart(a.fileCreatedAt.timeIntervalSince(date))
    }

    /// `seconds` is the asset's time minus the journal photo's: negative is earlier.
    static func apart(_ seconds: TimeInterval) -> String {
        let side = seconds < 0 ? "earlier" : "later"
        let s = Int(abs(seconds).rounded())
        if s < 1 { return "same second" }
        if s < 60 { return "\(s) s \(side)" }
        let m = Int((Double(s) / 60).rounded())
        if m < 60 { return "\(m) min \(side)" }
        if s < 48 * 3600 {
            let h = m / 60, rest = m % 60
            return rest == 0 ? "\(h) h \(side)" : "\(h) h \(rest) min \(side)"
        }
        return "\(Int((Double(s) / 86400).rounded())) days \(side)"
    }
}
