import AppleJournalExport
import Foundation

/// One choice about a journal photo or video. `review`: the Immich asset of a review item
/// (`immichAssetId` nil for "Not in Immich"); `override`: a corrected match (from the
/// report); `omit`: the item is left out (neither linked nor uploaded).
public struct MediaDecision: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case review, override, omit }

    public var kind: Kind
    public var entryFile: String
    public var assetId: String
    public var immichAssetId: String?

    public init(kind: Kind, entryFile: String, assetId: String, immichAssetId: String?) {
        self.kind = kind
        self.entryFile = entryFile
        self.assetId = assetId
        self.immichAssetId = immichAssetId
    }

    private enum Keys: String, CodingKey { case kind, entryFile, assetId, immichAssetId }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        entryFile = try c.decode(String.self, forKey: .entryFile)
        assetId = try c.decode(String.self, forKey: .assetId)
        immichAssetId = try c.decodeIfPresent(String.self, forKey: .immichAssetId)
    }

    /// `immichAssetId` is always written, as null for "Not in Immich" and for `omit`.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(entryFile, forKey: .entryFile)
        try c.encode(assetId, forKey: .assetId)
        try c.encode(immichAssetId, forKey: .immichAssetId)
    }

    var key: String { Matcher.key(entryFile: entryFile, assetId: assetId) }
}

/// The day an entry belongs to. `to` equals `from` when the entry keeps its day.
public struct DayDecision: Codable, Equatable, Hashable, Sendable {
    public var entryFile: String
    public var from: String
    public var to: String

    public init(entryFile: String, from: String, to: String) {
        self.entryFile = entryFile
        self.from = from
        self.to = to
    }
}

/// `<out>/decisions.json`, schema 2:
/// `{"schema": 2, "matches": "<sha256 of matches.json>", "media": [...], "days": [...]}`.
public struct DecisionsFile: Codable, Equatable, Sendable {
    public static let currentSchema = 2

    /// The SHA-256 (hex) of the `matches.json` the choices were made for.
    public var matches: String
    public var media: [MediaDecision]
    public var days: [DayDecision]

    public init(matches: String, media: [MediaDecision] = [], days: [DayDecision] = []) {
        self.matches = matches
        self.media = media
        self.days = days
    }

    private enum Keys: String, CodingKey { case schema, matches, media, days, decisions }

    /// Reads schema 2, and schema 1 (the report's file: `decisions` and no days).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let schema = try c.decode(Int.self, forKey: .schema)
        matches = try c.decode(String.self, forKey: .matches)
        switch schema {
        case 1:
            media = try c.decode([MediaDecision].self, forKey: .decisions)
            days = []
        case 2:
            media = try c.decode([MediaDecision].self, forKey: .media)
            days = try c.decode([DayDecision].self, forKey: .days)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .schema, in: c, debugDescription: "Unknown decisions schema \(schema)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(Self.currentSchema, forKey: .schema)
        try c.encode(matches, forKey: .matches)
        try c.encode(media, forKey: .media)
        try c.encode(days, forKey: .days)
    }
}

/// Reads and writes `<out>/decisions.json`.
public enum DecisionStore {
    public struct Loaded: Sendable {
        /// The choices, with `matches` set to the current `matches.json`.
        public var decisions: DecisionsFile
        /// False when the file was made for another `matches.json`: keep only the choices that
        /// still fit (`fitting`).
        public var sameMatches: Bool
        /// Where the file from another `matches.json` was copied before it is replaced.
        public var backup: URL?
    }

    public static func file(out: URL) -> URL {
        out.appendingPathComponent("decisions.json")
    }

    /// Writes the file atomically: a crash leaves the old file or the new one, never half.
    public static func save(_ decisions: DecisionsFile, out: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try (encoder.encode(decisions) + Data("\n".utf8))
            .write(to: file(out: out), options: .atomic)
    }

    /// The saved choices for `matches` (the SHA-256 of `matches.json`). No file: nothing
    /// decided. A damaged file or an unknown schema throws (the file is left alone). A file for
    /// another `matches.json` is copied to `decisions-<time>.json` first.
    public static func load(out: URL, matches: String) throws -> Loaded {
        let url = file(out: out)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Loaded(decisions: DecisionsFile(matches: matches), sameMatches: true, backup: nil)
        }
        var decisions = try JSONDecoder().decode(DecisionsFile.self, from: Data(contentsOf: url))
        guard decisions.matches != matches else {
            return Loaded(decisions: decisions, sameMatches: true, backup: nil)
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        var backup = out.appendingPathComponent("decisions-\(f.string(from: Date())).json")
        var n = 2
        while FileManager.default.fileExists(atPath: backup.path) {
            backup = out.appendingPathComponent("decisions-\(f.string(from: Date()))-\(n).json")
            n += 1
        }
        try FileManager.default.copyItem(at: url, to: backup)
        decisions.matches = matches
        return Loaded(decisions: decisions, sameMatches: false, backup: backup)
    }

    /// The choices that still fit the current results: `omit` for any item; `review` for a
    /// review item when the asset is still a candidate (or "Not in Immich"); `override` for a
    /// match when the asset is still a candidate (or none); a day when the entry still has
    /// that day.
    public static func fitting(
        _ decisions: DecisionsFile, entries: [ExportEntry], results: [MatchResult]
    ) -> DecisionsFile {
        let index = MatchStore.index(results)
        let days = Dictionary(entries.map { ($0.sourceFile, $0.day) }, uniquingKeysWith: { a, _ in a })
        let media = decisions.media.filter { d in
            guard let r = index[d.key] else { return false }
            switch d.kind {
            case .omit:
                return true
            case .review:
                return r.status == .review && (d.immichAssetId.map(r.candidates.contains) ?? true)
            case .override:
                return r.status == .matched && (d.immichAssetId.map(r.candidates.contains) ?? true)
            }
        }
        let kept = decisions.days.filter { days[$0.entryFile] == $0.from }
        return DecisionsFile(matches: decisions.matches, media: media, days: kept)
    }
}
