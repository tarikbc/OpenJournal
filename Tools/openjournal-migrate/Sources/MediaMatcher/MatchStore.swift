import Foundation

/// `<out>/matches.json`: every result so far, so a stopped run can resume.
public enum MatchStore {
    public static func file(out: URL) -> URL {
        out.appendingPathComponent("matches.json")
    }

    /// Writes the results sorted by entry file (assets keep their order inside an entry).
    /// The write is atomic: a crash leaves the old file or the new one, never half of one.
    public static func save(_ results: [MatchResult], out: URL) throws {
        let sorted = results.enumerated()
            .sorted { ($0.element.entryFile, $0.offset) < ($1.element.entryFile, $1.offset) }
            .map(\.element)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(sorted).write(to: file(out: out), options: .atomic)
    }

    /// The saved results, or none when there is no file yet. A damaged file throws.
    public static func load(out: URL) throws -> [MatchResult] {
        let url = file(out: out)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([MatchResult].self, from: Data(contentsOf: url))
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
            case nil: break
            }
        }
    }

    public var total: Int { matched + review + unmatched + skipped }
}
