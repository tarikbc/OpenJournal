import AppleJournalExport
import Foundation

/// One review item as the page receives it. Pictures are numbers: `img/j/<n>` (journal) and
/// `img/i/<n>` (Immich), so no file name or id is in a URL and the server serves only these.
/// Videos play from `vid/j/<n>` (a journal video of a photo item) and `vid/i/<n>` (an Immich
/// video, through the server). All text is set with `textContent` on the page, never parsed as
/// HTML.
struct PageItem: Encodable, Sendable {
    var id: Int
    /// `photo`, `move` or `which`.
    var type: String
    var title: String?
    /// The entry's day (photo), or the day it has now (move).
    var day: String?
    var context: String?
    var hint: String?
    var journal: Int?
    var video: Bool?
    var candidates: [Int]?
    /// The Immich asset type of each candidate, `IMAGE` or `VIDEO`.
    var candidateTypes: [String]?
    /// Index into `candidates`.
    var suggested: Int?
    /// Move: the day it would move to.
    var to: String?
    var strong: Bool?
    var reason: String?
    var photos: [Int]?
    /// Which: the empty day.
    var empty: String?
    var keep: String?
    var entries: [PageEntry]?
    var choice: String?
}

struct PageEntry: Encodable, Sendable {
    var title: String?
    var day: String
    var photos: [Int]
    var hint: String
}

/// The page's view of a `ReviewState`, and the pictures it may ask for.
struct ReviewCatalog: Sendable {
    /// Export files (relative to the export root), by `img/j/<n>`.
    let journalFiles: [String]
    /// Immich ids, by `img/i/<n>`.
    let immichIds: [String]
    /// True for an Immich id of a video, by `img/i/<n>`.
    let immichVideos: [Bool]
    /// The `img/j/<n>` numbers of photo items' videos the page may play from `vid/j/<n>`.
    let journalVideos: Set<Int>
    /// The items without their choices.
    let pages: [PageItem]

    static let stripPhotos = 8

    init(state: ReviewState) {
        var journal: [String] = []
        var journalIndex: [String: Int] = [:]
        var immich: [String] = []
        var immichVideos: [Bool] = []
        var immichIndex: [String: Int] = [:]
        var journalVideos = Set<Int>()
        func j(_ file: String) -> Int {
            if let n = journalIndex[file] { return n }
            journal.append(file)
            journalIndex[file] = journal.count - 1
            return journal.count - 1
        }
        func i(_ id: String, video: Bool) -> Int {
            if let n = immichIndex[id] { return n }
            immich.append(id)
            immichVideos.append(video)
            immichIndex[id] = immich.count - 1
            return immich.count - 1
        }
        func strip(_ file: String) -> [Int] {
            guard let entry = state.entry(file) else { return [] }
            let files = entry.assets.filter { a in
                guard a.kind.isMatchable, let f = a.file else { return false }
                let ext = (f as NSString).pathExtension.lowercased()
                return a.kind != .thirdPartyMedia || Matcher.imageExtensions.contains(ext)
                    || Matcher.videoExtensions.contains(ext)
            }.compactMap(\.file)
            var seen = Set<String>()
            return files.filter { seen.insert($0).inserted }.prefix(Self.stripPhotos).map(j)
        }
        func count(_ n: Int) -> String { n == 1 ? "1 entry" : "\(n) entries" }

        var pages: [PageItem] = []
        for item in state.items {
            var page = PageItem(id: item.id, type: "")
            switch item.kind {
            case .photo(let p):
                page.type = "photo"
                page.title = p.title
                page.day = Days.label(p.day)
                page.context = p.context
                page.hint = p.hint
                page.journal = p.file.map(j)
                page.video = p.isVideo
                if p.isVideo, let file = p.file, ReviewVideos.type(ofFile: file) != nil {
                    journalVideos.insert(j(file))
                }
                // The matcher offers only assets of the journal item's type (Matcher.score).
                page.candidates = p.candidates.map { i($0, video: p.isVideo) }
                page.candidateTypes = p.candidates.map { _ in p.isVideo ? "VIDEO" : "IMAGE" }
                page.suggested = p.suggested.flatMap { p.candidates.firstIndex(of: $0) }
            case .move(let m):
                page.type = "move"
                page.title = state.entry(m.entryFile)?.title
                page.day = Days.label(m.from)
                page.to = Days.label(m.to)
                page.strong = m.strong
                let to = Days.short(m.to)
                page.reason =
                    m.strong
                    ? "\(Days.short(m.from)) has \(count(state.dayCounts[m.from] ?? 0)) and \(to) has none. Most of this entry's photos were taken on \(to)."
                    : "\(to) has no entry. Most of this entry's photos were taken on \(to)."
                page.photos = strip(m.entryFile)
            case .which(let w):
                page.type = "which"
                page.empty = Days.label(w.emptyDay)
                let empty = Days.short(w.emptyDay)
                let days = Set(w.entries.map(\.from))
                if w.entries.allSatisfy({ state.photoDays[$0.entryFile] == w.emptyDay }) {
                    page.reason = "Their photos were taken on \(empty), which has no entry."
                } else if days.count == 1, let day = days.first {
                    page.reason = "\(Days.short(day)) has \(count(state.dayCounts[day] ?? 0)) and \(empty) has none. Was one of them written for \(empty)?"
                } else {
                    page.reason = "\(empty) has no entry."
                }
                page.keep = days.count == 1 ? "Keep all on \(Days.short(days.first!))" : "Keep all on their days"
                page.entries = w.entries.map { e in
                    let photos = strip(e.entryFile)
                    let hint =
                        photos.isEmpty
                        ? "No photos"
                        : state.photoDays[e.entryFile].map { "Photos from \(Days.short($0))" } ?? "No dated photos"
                    return PageEntry(
                        title: state.entry(e.entryFile)?.title, day: Days.label(e.from), photos: photos,
                        hint: hint)
                }
            }
            pages.append(page)
        }
        self.journalFiles = journal
        self.immichIds = immich
        self.immichVideos = immichVideos
        self.journalVideos = journalVideos
        self.pages = pages
    }

    /// `{"items": [...], "counts": {...}, "start": <first open item or null>, "search": <bool>}`.
    /// `search`: "Show more from Immich" can search (there is an API key).
    func stateJSON(_ state: ReviewState, search: Bool = false) throws -> Data {
        struct Body: Encodable {
            let items: [PageItem]
            let counts: ReviewCounts
            let start: Int?
            let search: Bool
            private enum Keys: String, CodingKey { case items, counts, start, search }
            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(items, forKey: .items)
                try c.encode(counts, forKey: .counts)
                try c.encode(start, forKey: .start)
                try c.encode(search, forKey: .search)
            }
        }
        let items = pages.map { p -> PageItem in
            var p = p
            p.choice = state.choice(for: p.id)
            return p
        }
        return try JSONEncoder().encode(
            Body(items: items, counts: state.counts, start: state.firstOpen, search: search))
    }
}
