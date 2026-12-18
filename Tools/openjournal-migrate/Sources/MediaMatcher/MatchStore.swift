import CryptoKit
import Foundation

/// The content of `<out>/matches.json`:
/// `{"schema": 1, "matcherVersion": 2, "config": {...}, "reportId": "...", "results": [...]}`.
public struct MatchFile: Codable, Sendable, Equatable {
    public static let currentSchema = 1

    public var schema: Int
    /// `Matcher.version` of the run that made `results`.
    public var matcherVersion: Int
    /// The thresholds of that run. Nil only when an older file's values cannot be read.
    public var config: MatcherConfig?
    /// Set when the report is built; `report.html` carries the same id. Nil before.
    public var reportId: String?
    public var results: [MatchResult]

    public init(config: MatcherConfig, results: [MatchResult], reportId: String? = nil) {
        self.init(
            schema: Self.currentSchema, matcherVersion: Matcher.version, config: config,
            reportId: reportId, results: results)
    }

    init(
        schema: Int, matcherVersion: Int, config: MatcherConfig?, reportId: String?,
        results: [MatchResult]
    ) {
        self.schema = schema
        self.matcherVersion = matcherVersion
        self.config = config
        self.reportId = reportId
        self.results = results
    }

    /// True when `results` were made by this matcher version with `config`, so a rerun may reuse them.
    public func sameRules(_ config: MatcherConfig) -> Bool {
        schema == Self.currentSchema && matcherVersion == Matcher.version && self.config == config
    }

    private enum Keys: String, CodingKey { case schema, matcherVersion, config, reportId, results }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        schema = try c.decode(Int.self, forKey: .schema)
        matcherVersion = try c.decode(Int.self, forKey: .matcherVersion)
        // Thresholds of another version may not decode; they then never equal the current ones.
        config = (try? c.decodeIfPresent(MatcherConfig.self, forKey: .config)) ?? nil
        reportId = try c.decodeIfPresent(String.self, forKey: .reportId)
        results = try c.decode([MatchResult].self, forKey: .results)
    }

    /// Every key is written, `reportId` as null before the report is built.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(matcherVersion, forKey: .matcherVersion)
        try c.encode(config, forKey: .config)
        try c.encode(reportId, forKey: .reportId)
        try c.encode(results, forKey: .results)
    }
}

/// What ties a report to `matches.json`: the report id in both, and the SHA-256 (hex) of
/// `matches.json` as written, which the report copies into `decisions.json`.
public struct ReportStamp: Sendable, Equatable {
    public let reportId: String
    public let matches: String
}

/// `<out>/matches.json`: every result so far, so a stopped run can resume.
public enum MatchStore {
    public static func file(out: URL) -> URL {
        out.appendingPathComponent("matches.json")
    }

    /// Writes the file with the results sorted by entry file (assets keep their order inside
    /// an entry), and returns the bytes written. The write is atomic: a crash leaves the old
    /// file or the new one, never half of one.
    @discardableResult
    public static func save(_ matches: MatchFile, out: URL) throws -> Data {
        var sorted = matches
        sorted.results = matches.results.enumerated()
            .sorted { ($0.element.entryFile, $0.offset) < ($1.element.entryFile, $1.offset) }
            .map(\.element)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(sorted)
        try data.write(to: file(out: out), options: .atomic)
        return data
    }

    /// The saved file, or nil when there is none yet. A damaged file throws. A file from before
    /// schema 1 (a bare list of results) loads as an empty file of matcher version 1, so none
    /// of its results is reused.
    public static func load(out: URL) throws -> MatchFile? {
        let url = file(out: out)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let first = data.first { !Set<UInt8>([0x20, 0x09, 0x0A, 0x0D]).contains($0) }
        if first == UInt8(ascii: "[") {
            return MatchFile(schema: 0, matcherVersion: 1, config: nil, reportId: nil, results: [])
        }
        return try JSONDecoder().decode(MatchFile.self, from: data)
    }

    /// Gives `matches.json` a new random report id and returns it with the SHA-256 of the file
    /// as written. Refuses a missing file and one from before schema 1 (left untouched).
    public static func stampReport(out: URL) throws -> ReportStamp {
        guard var matches = try load(out: out), matches.schema == MatchFile.currentSchema else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        matches.reportId = UUID().uuidString.lowercased()
        let data = try save(matches, out: out)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return ReportStamp(reportId: matches.reportId!, matches: sha)
    }

    /// Results by `Matcher.key(entryFile:assetId:)`, the form `Matcher.match` takes.
    public static func index(_ results: [MatchResult]) -> [String: MatchResult] {
        var out: [String: MatchResult] = [:]
        for r in results { out[Matcher.key(entryFile: r.entryFile, assetId: r.assetId)] = r }
        return out
    }
}

/// Counts per status and per method of matched results.
public struct MatchCounts: Sendable, Equatable {
    public var matched = 0
    public var review = 0
    public var unmatched = 0
    public var skipped = 0
    public var byTime = 0
    public var byTimeAndPicture = 0
    public var byPicture = 0
    /// Both shifted time methods (a capture time stored in another time zone).
    public var byTimeShifted = 0

    public init() {}

    public init(_ results: some Sequence<MatchResult>) {
        for r in results {
            switch r.status {
            case .matched: matched += 1
            case .review: review += 1
            case .unmatched: unmatched += 1
            case .skipped: skipped += 1
            }
            switch r.method {
            case .time?: byTime += 1
            case .timeAndPicture?: byTimeAndPicture += 1
            case .picture?: byPicture += 1
            case .timeShifted?, .timeShiftedAndPicture?: byTimeShifted += 1
            case nil: break
            }
        }
    }

    public var total: Int { matched + review + unmatched + skipped }
}
