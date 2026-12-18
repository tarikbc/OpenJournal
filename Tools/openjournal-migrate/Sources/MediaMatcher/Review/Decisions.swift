import AppleJournalExport
import Foundation

/// One choice about a journal photo or video. `review`: the Immich asset of a review item
/// (`immichAssetId` nil for "Not in Immich"); `override`: a corrected match (from the
/// report); `omit`: the item is left out (neither linked nor uploaded).
///
/// `picked` is `"search"` for a `review` choice of an asset from "Show more from Immich": that
/// asset is not among the result's `candidates`, and the import links it all the same. It is
/// left out of the file for every other choice.
public struct MediaDecision: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case review, override, omit }

    /// The `picked` value of a pick from "Show more from Immich".
    public static let searchPick = "search"

    public var kind: Kind
    public var entryFile: String
    public var assetId: String
    public var immichAssetId: String?
    public var picked: String?

    public init(kind: Kind, entryFile: String, assetId: String, immichAssetId: String?, picked: String? = nil) {
        self.kind = kind
        self.entryFile = entryFile
        self.assetId = assetId
        self.immichAssetId = immichAssetId
        self.picked = picked
    }

    private enum Keys: String, CodingKey { case kind, entryFile, assetId, immichAssetId, picked }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        entryFile = try c.decode(String.self, forKey: .entryFile)
        assetId = try c.decode(String.self, forKey: .assetId)
        immichAssetId = try c.decodeIfPresent(String.self, forKey: .immichAssetId)
        picked = try c.decodeIfPresent(String.self, forKey: .picked)
    }

    /// `immichAssetId` is always written, as null for "Not in Immich" and for `omit`; `picked`
    /// only when set.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(entryFile, forKey: .entryFile)
        try c.encode(assetId, forKey: .assetId)
        try c.encode(immichAssetId, forKey: .immichAssetId)
        try c.encodeIfPresent(picked, forKey: .picked)
    }

    /// A pick from "Show more from Immich".
    var isSearchPick: Bool { kind == .review && picked == Self.searchPick && immichAssetId != nil }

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
        /// The SHA-256 the file was made for, when it is another `matches.json`.
        public var previousMatches: String?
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
    /// another `matches.json` is copied to `decisions-<time>.json` first; keep only the choices
    /// that still answer the same question (`fitting`).
    public static func load(out: URL, matches: String) throws -> Loaded {
        let url = file(out: out)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Loaded(decisions: DecisionsFile(matches: matches), sameMatches: true)
        }
        var decisions = try JSONDecoder().decode(DecisionsFile.self, from: Data(contentsOf: url))
        guard decisions.matches != matches else {
            return Loaded(decisions: decisions, sameMatches: true)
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
        let previous = decisions.matches
        decisions.matches = matches
        return Loaded(decisions: decisions, sameMatches: false, backup: backup, previousMatches: previous)
    }

    /// The choices for an earlier `matches.json` that still answer the same question, given
    /// its results (`previous`, from its snapshot) and the current ones. A photo choice stays only
    /// when its item has the same status, and for a review item the same candidates (in any
    /// order), for a match the same Immich asset. A pick from "Show more from Immich" names the
    /// asset whatever the candidates are: it stays while the item is still in review. Day choices
    /// never stay: the day questions depend on every entry's photos, so they are asked again.
    /// Without `previous` nothing stays.
    public static func fitting(
        _ decisions: DecisionsFile, previous: [MatchResult]?, results: [MatchResult]
    ) -> DecisionsFile {
        guard let previous else { return DecisionsFile(matches: decisions.matches) }
        let before = MatchStore.index(previous)
        let now = MatchStore.index(results)
        let media = decisions.media.filter { d in
            if d.isSearchPick { return now[d.key]?.status == .review }
            guard let o = before[d.key], let r = now[d.key], o.status == r.status else { return false }
            switch r.status {
            case .review:
                guard Set(o.candidates) == Set(r.candidates) else { return false }
            case .matched:
                guard o.immichAssetId == r.immichAssetId else { return false }
            case .unmatched, .skipped:
                break
            }
            switch d.kind {
            case .omit: return true
            case .review: return r.status == .review && (d.immichAssetId.map(r.candidates.contains) ?? true)
            case .override: return r.status == .matched && (d.immichAssetId.map(r.candidates.contains) ?? true)
            }
        }
        return DecisionsFile(matches: decisions.matches, media: media, days: [])
    }

    /// Where the review keeps a copy of a `matches.json` by its SHA-256, so the questions of an
    /// earlier run can be compared after `match` replaces the file. Nil for anything but 64 hex
    /// digits, so a value read from a file never makes a path.
    static func snapshotFile(sha: String, out: URL) -> URL? {
        guard sha.count == 64, sha.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }) else { return nil }
        return out.appendingPathComponent("cache/review/matches-\(sha).json")
    }

    /// Keeps `data` (the bytes of `matches.json`) as the snapshot for `sha`, once.
    public static func keepSnapshot(_ data: Data, sha: String, out: URL) throws {
        guard let url = snapshotFile(sha: sha, out: out),
            !FileManager.default.fileExists(atPath: url.path)
        else { return }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
    }

    /// The snapshot for `sha`, or nil when there is none.
    public static func snapshot(sha: String, out: URL) -> Data? {
        snapshotFile(sha: sha, out: out).flatMap { try? Data(contentsOf: $0) }
    }
}
