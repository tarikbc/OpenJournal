import Foundation

/// What a search keeps. Each filter that is on must pass; no filter at all is "All".
public struct SearchFilter: Equatable, Sendable {
    /// Only entries with a photo or a video.
    public var withPhotos: Bool
    /// Only entries with a place.
    public var withPlaces: Bool
    /// Only entries whose journal day is in this year.
    public var year: Int?

    public init(withPhotos: Bool = false, withPlaces: Bool = false, year: Int? = nil) {
        self.withPhotos = withPhotos
        self.withPlaces = withPlaces
        self.year = year
    }

    /// No filter is on ("All").
    public var isEmpty: Bool { !withPhotos && !withPlaces && year == nil }
}

/// A text exactly as it is shown, and the parts of it that matched the query.
public struct HighlightedText: Equatable, Sendable {
    public let text: String
    /// Ranges of `text` itself, on character boundaries: sorted, never empty, never overlapping or touching.
    public let marks: [Range<String.Index>]

    public init(text: String, marks: [Range<String.Index>] = []) {
        self.text = text
        self.marks = marks
    }
}

/// One entry that matched: what its search row shows.
public struct SearchHit: Equatable, Sendable, Identifiable {
    public let id: UUID
    /// The journal day (`yyyy-MM-dd`).
    public let day: String
    /// The title with its marks; nil when the entry has no title.
    public let title: HighlightedText?
    /// About 160 characters of the plain text around the first match (the start of the text when only the title or a
    /// place matched), on one line, with "…" where it was cut.
    public let snippet: HighlightedText
    /// The names of the entry's places, in order.
    public let placeNames: [String]
    /// The entry's first photo or video, for the row's thumbnail.
    public let firstMedia: MediaRef?
}

/// The hits of one month, in the order of the entries searched.
public struct SearchMonth: Equatable, Sendable, Identifiable {
    /// `yyyy-MM`.
    public let month: String
    public let hits: [SearchHit]

    public var id: String { month }
}

/// A place whose name has every word of the query.
public struct PlaceMatch: Equatable, Sendable, Identifiable {
    /// The name as the first entry with it writes it.
    public let name: String
    /// The entries that pass the filter and have this place.
    public let entryCount: Int

    public init(name: String, entryCount: Int) {
        self.name = name
        self.entryCount = entryCount
    }

    public var id: String { name }
}

public struct SearchResults: Equatable, Sendable {
    public static let empty = SearchResults(months: [], places: [])

    /// Newest month first.
    public let months: [SearchMonth]
    /// Most entries first, then by name.
    public let places: [PlaceMatch]

    public init(months: [SearchMonth], places: [PlaceMatch]) {
        self.months = months
        self.places = places
    }

    public var isEmpty: Bool { months.isEmpty && places.isEmpty }

    public var hitCount: Int { months.reduce(0) { $0 + $1.hits.count } }
}

/// The entries made ready for many searches: the text each one shows (title, plain text on one line, places) and its
/// folded form (`EntrySearch` ignores case and accents). It lives in memory only, for as long as its owner keeps it;
/// nothing here is written anywhere. Building it reads all the text once; a search then compares folded bytes.
public struct SearchIndex: Sendable {
    struct Document: Sendable {
        let entry: Entry
        /// The title as shown (trimmed), folded. Nil without a title.
        let title: FoldedText?
        /// `EntrySearch.plain(body)` on one line, folded.
        let body: FoldedText
        /// The folded place names, in the entry's order.
        let placeNames: [[UInt8]]
        /// The folded place names and addresses.
        let placeTexts: [[UInt8]]

        init(_ entry: Entry, folder: inout Folder) {
            self.entry = entry
            let title = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.title = title.isEmpty ? nil : FoldedText(title, folder: &folder)
            body = FoldedText(EntrySearch.plainOneLine(entry.body), folder: &folder)
            placeNames = entry.places.map { folder.fold($0.name) }
            placeTexts = placeNames + entry.places.compactMap { $0.address.map { folder.fold($0) } }
        }
    }

    let documents: [Document]
    /// The years with entries, newest first.
    public let years: [Int]

    /// Indexes `entries`. With `previous`, an entry that is the same as when `previous` was built keeps its folded text
    /// (only new and changed entries are read again).
    public init(_ entries: [Entry], reusing previous: SearchIndex? = nil) {
        var folder = Folder()
        var reusable: [UUID: Document] = [:]
        for document in previous?.documents ?? [] { reusable[document.entry.id] = document }
        documents = entries.map { entry in
            if let document = reusable[entry.id], document.entry == entry { return document }
            return Document(entry, folder: &folder)
        }
        years = EntrySearch.years(in: entries)
    }

    /// The number of entries.
    public var count: Int { documents.count }
}

/// Search over decrypted entries, on this device only.
///
/// The query is split into words at spaces. An entry matches when every word is in its title, its plain text
/// (`plain(_:)`), or the name or address of one of its places. Case and accents do not count ("coracao" finds
/// "coração"). The query's words and the text are normalized the same way: Markdown `*` and `_` around words are
/// dropped from both (so "**bold**" finds "bold"); a `*` or `_` that is not Markdown ("snake_case", "5 * 3") stays in
/// both. The marks are ranges of the exact strings a hit shows, found with the same folding as the match.
public enum EntrySearch {
    /// The length of a snippet, without its "…".
    public static let snippetLength = 160
    /// How many characters a snippet shows before the first match (then back to the start of that word).
    public static let snippetLead = 40

    /// Searches `entries` (in the order given; the repository's is newest journal day first).
    public static func search(_ query: String, in entries: [Entry], filter: SearchFilter) -> SearchResults {
        search(query, in: SearchIndex(entries), filter: filter)
    }

    /// Searches the entries of `index`. An empty query with a filter gives every entry that passes the filter; an
    /// empty query with no filter gives `.empty`. Matching places (names that have every word) come only with words.
    public static func search(_ query: String, in index: SearchIndex, filter: SearchFilter) -> SearchResults {
        var folder = Folder()
        let words = Self.words(query, folder: &folder)
        guard !words.isEmpty || !filter.isEmpty else { return .empty }
        let yearPrefix = filter.year.map { String(format: "%04d-", $0) }

        var hitsByMonth: [String: [SearchHit]] = [:]
        var places: [[UInt8]: (name: String, count: Int)] = [:]
        for document in index.documents {
            let entry = document.entry
            if filter.withPhotos, entry.media.isEmpty { continue }
            if filter.withPlaces, entry.places.isEmpty { continue }
            if let yearPrefix, !entry.day.hasPrefix(yearPrefix) { continue }

            if !words.isEmpty {
                var counted = Set<[UInt8]>()
                for (key, place) in zip(document.placeNames, entry.places)
                where counted.insert(key).inserted && words.allSatisfy({ FoldedText.find($0, in: key) != nil }) {
                    places[key, default: (place.name, 0)].count += 1
                }
            }
            guard words.allSatisfy({ document.contains($0) }) else { continue }
            let title = document.title.map { HighlightedText(text: $0.text, marks: $0.marks(of: words)) }
            let snippet = snippet(document.body, words: words, folder: &folder)
            let hit = SearchHit(
                id: entry.id, day: entry.day, title: title, snippet: snippet, placeNames: entry.places.map(\.name),
                firstMedia: entry.media.first)
            hitsByMonth[String(entry.day.prefix(7)), default: []].append(hit)
        }
        let months = hitsByMonth.keys.sorted(by: >).map { SearchMonth(month: $0, hits: hitsByMonth[$0] ?? []) }
        let placeMatches = places
            .sorted { a, b in
                a.value.count != b.value.count ? a.value.count > b.value.count : a.key.lexicographicallyPrecedes(b.key)
            }
            .map { PlaceMatch(name: $0.value.name, entryCount: $0.value.count) }
        return SearchResults(months: months, places: placeMatches)
    }

    /// The years of the entries' journal days, newest first.
    public static func years(in entries: [Entry]) -> [Int] {
        Set(entries.compactMap { CalendarDay($0.day)?.year }).sorted(by: >)
    }

    /// The entry's Markdown as plain text, line by line: no heading marks (`# `), quote marks (`> `) or list marks
    /// (`- `, `+ `, `* `) at the start of a line, and no `*` or `_` used as emphasis around words. A `*` or `_` inside
    /// a word or between spaces is text and stays.
    public static func plain(_ markdown: String) -> String {
        var writer = PlainWriter(oneLine: false, capacity: markdown.utf8.count)
        writePlain(markdown, to: &writer)
        return writer.text
    }

    // MARK: Helpers

    /// `plain(_:)` on one line: every run of spaces and line breaks becomes one space, none at either end.
    static func plainOneLine(_ markdown: String) -> String {
        var writer = PlainWriter(oneLine: true, capacity: markdown.utf8.count)
        writePlain(markdown, to: &writer)
        return writer.text
    }

    /// The query's words, normalized as the text is (`inlinePlain`), folded, without repeats.
    static func words(_ query: String, folder: inout Folder) -> [[UInt8]] {
        var seen = Set<[UInt8]>()
        var words: [[UInt8]] = []
        for word in query.split(whereSeparator: \.isWhitespace) {
            let folded = folder.fold(inlinePlain(word))
            if !folded.isEmpty, seen.insert(folded).inserted { words.append(folded) }
        }
        return words
    }

    /// The text without the `*` and `_` runs that open or close emphasis (`writeInline`), as in a line of `plain(_:)`.
    static func inlinePlain<S: StringProtocol>(_ text: S) -> String {
        var writer = PlainWriter(oneLine: false, capacity: text.utf8.count)
        writeInline(Array(text.unicodeScalars)[...], to: &writer)
        return writer.text
    }

    /// Writes each line of `markdown` without its leading spaces and Markdown block marks, then its inline text.
    private static func writePlain(_ markdown: String, to writer: inout PlainWriter) {
        let scalars = Array(markdown.unicodeScalars)
        var lineStart = 0
        var i = 0
        var isFirst = true
        while i <= scalars.count {
            if i == scalars.count || Self.isLineBreak(scalars[i]) {
                if !isFirst { writer.lineBreak() }
                isFirst = false
                writeInline(lineContent(scalars[lineStart..<i]), to: &writer)
                // "\r\n" is one line break.
                if i + 1 < scalars.count, scalars[i] == "\r", scalars[i + 1] == "\n" { i += 1 }
                lineStart = i + 1
            }
            i += 1
        }
    }

    /// The line without its leading spaces and tabs, a heading mark (`#` to `######` and a space), quote marks
    /// (`> `), and one list mark (`- `, `+ `, `* `).
    private static func lineContent(_ line: ArraySlice<Unicode.Scalar>) -> ArraySlice<Unicode.Scalar> {
        var rest = line.drop { $0 == " " || $0 == "\t" }
        let hashes = rest.prefix { $0 == "#" }.count
        if hashes > 0, rest.dropFirst(hashes).first == " " {
            return rest.dropFirst(hashes + 1)
        }
        while rest.starts(with: [">", " "]) { rest = rest.dropFirst(2) }
        for marker: Unicode.Scalar in ["-", "+", "*"] where rest.starts(with: [marker, " "]) {
            return rest.dropFirst(2)
        }
        return rest
    }

    /// Writes the text without the runs of `*` or `_` that open or close emphasis: a run with a non-space on one side
    /// and a space, a punctuation mark, a symbol or the end of the text on the other. Runs inside a word
    /// ("snake_case") or between spaces ("5 * 3") stay.
    private static func writeInline(_ text: ArraySlice<Unicode.Scalar>, to writer: inout PlainWriter) {
        var i = text.startIndex
        while i < text.endIndex {
            let scalar = text[i]
            guard scalar == "*" || scalar == "_" else {
                writer.write(scalar)
                i += 1
                continue
            }
            var end = i
            while end < text.endIndex, text[end] == scalar { end += 1 }
            let before = i > text.startIndex ? text[i - 1] : nil
            let after = end < text.endIndex ? text[end] : nil
            let opens = after.map { !isSpace($0) } == true && isEdge(before)
            let closes = before.map { !isSpace($0) } == true && isEdge(after)
            if !(opens || closes) {
                for kept in text[i..<end] { writer.write(kept) }
            }
            i = end
        }
    }

    private static func isLineBreak(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029: true
        default: false
        }
    }

    static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII ? scalar == " " || (0x09...0x0D).contains(scalar.value) : scalar.properties.isWhitespace
    }

    /// A space, a punctuation mark, a symbol, or the end of the text: where emphasis can open or close.
    private static func isEdge(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar else { return true }
        if isSpace(scalar) { return true }
        if scalar.isASCII { return !(scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)) }
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
            .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }

    /// The snippet of a hit: `snippetLength` characters of the one-line plain text from `snippetLead` characters before
    /// the first match (back to the start of that word), or from the start when no word is in the text; "…" where it
    /// was cut. The marks are found again in the snippet string itself.
    private static func snippet(_ body: FoldedText, words: [[UInt8]], folder: inout Folder) -> HighlightedText {
        let text = body.text
        var start = text.startIndex
        var mustShow = text.startIndex
        let first = words.compactMap { word in body.firstMatch(of: word).map { (offset: $0, count: word.count) } }
            .min { $0.offset < $1.offset }
        if let first {
            let match = body.index(atFolded: first.offset, roundingUp: false)
            mustShow = body.index(atFolded: first.offset + first.count, roundingUp: true)
            start = text.index(match, offsetBy: -snippetLead, limitedBy: text.startIndex) ?? text.startIndex
            // Back to the start of the word, unless the word is very long.
            var probe = start
            var steps = 0
            while probe > text.startIndex, steps < 30, !text[text.index(before: probe)].isWhitespace {
                probe = text.index(before: probe)
                steps += 1
            }
            if probe == text.startIndex || text[text.index(before: probe)].isWhitespace { start = probe }
            while start < match, text[start].isWhitespace { start = text.index(after: start) }
        }
        var end = text.index(start, offsetBy: snippetLength, limitedBy: text.endIndex) ?? text.endIndex
        if end < text.endIndex, !text[end].isWhitespace {
            // Do not cut a word in two when a space is near (and the match stays whole).
            var probe = end
            var steps = 0
            while probe > mustShow, steps < 20, !text[probe].isWhitespace {
                probe = text.index(before: probe)
                steps += 1
            }
            if probe > mustShow, text[probe].isWhitespace { end = probe }
        }
        var shown = String(text[start..<end])
        if start > text.startIndex { shown = "…" + shown }
        if end < text.endIndex {
            while shown.last?.isWhitespace == true { shown.removeLast() }
            shown += "…"
        }
        let folded = FoldedText(shown, folder: &folder)
        return HighlightedText(text: folded.text, marks: folded.marks(of: words))
    }
}

extension SearchIndex.Document {
    /// The word is in the title, the text, or a place's name or address.
    func contains(_ word: [UInt8]) -> Bool {
        if let title, title.firstMatch(of: word) != nil { return true }
        if body.firstMatch(of: word) != nil { return true }
        return placeTexts.contains { FoldedText.find(word, in: $0) != nil }
    }
}

// MARK: Plain text and folding

/// Collects plain text as UTF-8. On one line, every run of spaces and line breaks becomes one space, none at either
/// end.
struct PlainWriter {
    private var bytes: [UInt8] = []
    private let oneLine: Bool
    private var pendingSpace = false

    init(oneLine: Bool, capacity: Int) {
        self.oneLine = oneLine
        bytes.reserveCapacity(capacity)
    }

    var text: String { String(decoding: bytes, as: UTF8.self) }

    mutating func write(_ scalar: Unicode.Scalar) {
        if oneLine {
            if EntrySearch.isSpace(scalar) {
                pendingSpace = !bytes.isEmpty
                return
            }
            if pendingSpace {
                bytes.append(0x20)
                pendingSpace = false
            }
        }
        if scalar.isASCII {
            bytes.append(UInt8(scalar.value))
        } else {
            UTF8.encode(scalar) { bytes.append($0) }
        }
    }

    mutating func lineBreak() {
        if oneLine {
            pendingSpace = !bytes.isEmpty
        } else {
            bytes.append(0x0A)
        }
    }
}

/// Folds text for search, character by character: lower case and no accents
/// (`String.folding(options: [.caseInsensitive, .diacriticInsensitive])`), in precomposed UTF-8. ASCII takes a fast
/// path; other characters are folded once and kept for the rest of the run.
struct Folder {
    private var known: [Character: [UInt8]] = [:]

    /// Appends the folded bytes of `character`.
    mutating func append(_ character: Character, to bytes: inout [UInt8]) {
        let utf8 = character.utf8
        if utf8.count == 1, let byte = utf8.first {
            bytes.append((65...90).contains(byte) ? byte + 32 : byte)
            return
        }
        if let folded = known[character] {
            bytes += folded
            return
        }
        let folded = Array(
            String(character).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .precomposedStringWithCanonicalMapping.utf8)
        known[character] = folded
        bytes += folded
    }

    mutating func fold<S: StringProtocol>(_ text: S) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        for character in text { append(character, to: &bytes) }
        return bytes
    }
}

/// A string and its folded bytes (`Folder`), with the way back from a folded byte offset to the string's own
/// positions: a match in the folded bytes marks exactly the characters it came from, whatever the accents, emoji or
/// Unicode forms before it.
struct FoldedText: Sendable {
    /// A point where folded and original UTF-8 offsets meet. Anchors come in pairs, at the start and the end of each
    /// character whose folded bytes are not just its own byte; between pairs, both offsets move together one byte at
    /// a time (ASCII).
    struct Anchor: Sendable {
        let folded: Int
        let original: Int
    }

    let text: String
    let bytes: [UInt8]
    private let anchors: [Anchor]

    init(_ text: String, folder: inout Folder) {
        var text = text
        text.makeContiguousUTF8()
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        var anchors: [Anchor] = []
        let utf8 = Array(text.utf8)
        var i = 0
        while i < utf8.count {
            let byte = utf8[i]
            // An ASCII byte before another ASCII byte (or the end) is a whole character ("\r\n" aside, which no word
            // can split: words have no spaces).
            if byte < 0x80, i + 1 == utf8.count || utf8[i + 1] < 0x80 {
                bytes.append((65...90).contains(byte) ? byte + 32 : byte)
                i += 1
                continue
            }
            // Any other character (an accent, an emoji, a letter with a combining mark) is folded whole.
            let character = text[text.utf8.index(text.utf8.startIndex, offsetBy: i)]
            let size = character.utf8.count
            anchors.append(Anchor(folded: bytes.count, original: i))
            folder.append(character, to: &bytes)
            anchors.append(Anchor(folded: bytes.count, original: i + size))
            i += size
        }
        self.text = text
        self.bytes = bytes
        self.anchors = anchors
    }

    /// The folded offset of the first `word` at or after byte `from`.
    func firstMatch(of word: [UInt8], from: Int = 0) -> Int? {
        Self.find(word, in: bytes, from: from)
    }

    /// Every match of each word, as ranges of `text`, sorted, with overlapping and touching ranges joined.
    func marks(of words: [[UInt8]]) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        for word in words where !word.isEmpty {
            var from = 0
            while let offset = firstMatch(of: word, from: from) {
                let lower = index(atFolded: offset, roundingUp: false)
                let upper = index(atFolded: offset + word.count, roundingUp: true)
                if lower < upper { ranges.append(lower..<upper) }
                from = offset + word.count
            }
        }
        ranges.sort { $0.lowerBound < $1.lowerBound }
        var joined: [Range<String.Index>] = []
        for range in ranges {
            if let last = joined.last, range.lowerBound <= last.upperBound {
                joined[joined.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                joined.append(range)
            }
        }
        return joined
    }

    /// The index in `text` of the character at folded byte `folded`. Inside the folded bytes of one character: its
    /// start, or with `roundingUp` its end.
    func index(atFolded folded: Int, roundingUp: Bool) -> String.Index {
        let offset = originalOffset(atFolded: folded, roundingUp: roundingUp)
        return text.utf8.index(text.utf8.startIndex, offsetBy: min(offset, text.utf8.count))
    }

    private func originalOffset(atFolded folded: Int, roundingUp: Bool) -> Int {
        // The last anchor at or before `folded`.
        var low = 0
        var high = anchors.count
        while low < high {
            let middle = (low + high) / 2
            if anchors[middle].folded <= folded { low = middle + 1 } else { high = middle }
        }
        guard low > 0 else { return folded }
        let i = low - 1
        let anchor = anchors[i]
        if i.isMultiple(of: 2) {
            // At or inside the folded bytes of one character (its end anchor is after `folded`).
            guard folded > anchor.folded else { return anchor.original }
            return roundingUp ? anchors[i + 1].original : anchor.original
        }
        return anchor.original + (folded - anchor.folded)
    }

    /// The offset of the first `word` in `bytes` at or after `from`.
    static func find(_ word: [UInt8], in bytes: [UInt8], from: Int = 0) -> Int? {
        guard !word.isEmpty, from >= 0, bytes.count - from >= word.count else { return nil }
        return bytes.withUnsafeBytes { haystack in
            word.withUnsafeBytes { needle in
                guard let base = haystack.baseAddress, let found = memmem(
                    base + from, haystack.count - from, needle.baseAddress, needle.count)
                else { return nil }
                return base.distance(to: UnsafeRawPointer(found))
            }
        }
    }
}
