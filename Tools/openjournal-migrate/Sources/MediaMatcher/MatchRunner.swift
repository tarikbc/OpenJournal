import AppleJournalExport
import Foundation
import OpenJournalCore

/// Where a run is: the chunk just saved and the counts of this run so far.
public struct MatchProgress: Sendable {
    public let chunk: Int
    public let chunks: Int
    public let counts: MatchCounts
}

/// Immich answered 401 or 403 during a run: the key is wrong, revoked or lacks a
/// permission. Every later request would fail too, so the run stops.
public struct ImmichRefusedError: Error, Equatable, Sendable {
    public static let message = "Immich refused the key. Check the key and run again."

    public init() {}

    static func matches(_ error: Error) -> Bool {
        switch error {
        case ImmichError.unauthorized, ImmichError.forbidden: return true
        case VisionComparerError.http(401), VisionComparerError.http(403): return true
        default: return false
        }
    }
}

/// The outcome of `MatchRunner.run`.
public struct MatchRun: Sendable {
    /// Every saved result, in export order.
    public let results: [MatchResult]
    /// True when `matches.json` held results made by another matcher version or with other
    /// thresholds: none of them was reused, every item was matched again.
    public let rescoredAll: Bool
}

/// Runs the matcher over an export in chunks and saves `matches.json` after each chunk, so
/// a run of hours can stop at any time and resume where it stopped.
public struct MatchRunner: Sendable {
    public let matcher: Matcher
    public let out: URL
    public let chunkSize: Int
    let probe: @Sendable (URL) async throws -> MediaInfo

    public init(
        matcher: Matcher, out: URL, chunkSize: Int = 40,
        probe: @escaping @Sendable (URL) async throws -> MediaInfo = { try await MediaProbe.probe($0) }
    ) {
        self.matcher = matcher
        self.out = out
        self.chunkSize = chunkSize
        self.probe = probe
    }

    /// Cuts `entries` (sorted by day first) into chunks of about `target` entries. A chunk
    /// ends only where the day changes, so one day is never split.
    public static func chunks(_ entries: [ExportEntry], target: Int) -> [[ExportEntry]] {
        let sorted = entries.enumerated()
            .sorted { ($0.element.day, $0.offset) < ($1.element.day, $1.offset) }
            .map(\.element)
        var parts: [[ExportEntry]] = []
        var current: [ExportEntry] = []
        for entry in sorted {
            if current.count >= max(1, target), let last = current.last, last.day != entry.day {
                parts.append(current)
                current = []
            }
            current.append(entry)
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// Matches `entries` of `export`. Results already in `matches.json` are reused only when
    /// they were made by this matcher version with the same thresholds; then matched and
    /// review results keep their Immich assets, and unmatched or failed ones are tried again.
    /// Otherwise every earlier result is dropped and everything is matched again.
    /// On cancellation the finished chunks stay saved and `CancellationError` is thrown; the
    /// same when Immich refuses the key, with `ImmichRefusedError`.
    public func run(
        _ export: ExportParseResult, entries: [ExportEntry],
        progress: @Sendable (MatchProgress) -> Void
    ) async throws -> MatchRun {
        let earlier = try MatchStore.load(out: out)
        let reuse = earlier?.sameRules(matcher.config) == true
        var all = reuse ? MatchStore.index(earlier?.results ?? []) : [:]
        var files: [String: URL] = [:]
        for entry in export.entries {
            for asset in entry.assets {
                files[Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)] =
                    asset.file.map { export.root.appendingPathComponent($0) }
            }
        }
        let session = MatchSession()
        for (key, result) in all { session.claim(result, file: files[key]) }

        func save() throws {
            try MatchStore.save(
                MatchFile(config: matcher.config, results: Self.ordered(all, export.entries)),
                out: out)
        }
        let parts = Self.chunks(entries, target: chunkSize)
        var done: [MatchResult] = []
        for (i, part) in parts.enumerated() {
            try Task.checkCancellation()
            let results = try await matcher.match(
                part, exportFolder: export.root, probe: probe, already: all, session: session)
            for r in results { all[Matcher.key(entryFile: r.entryFile, assetId: r.assetId)] = r }
            done += results
            try save()
            progress(MatchProgress(chunk: i + 1, chunks: parts.count, counts: MatchCounts(done)))
        }
        // A suggestion is pre-selected in the report: across the whole run, never an asset that
        // another item holds, nor one that two items would get. Saved even for an export
        // without entries: the report needs a matches.json.
        Self.clearStaleSuggestions(&all)
        try save()
        return MatchRun(results: Self.ordered(all, export.entries), rescoredAll: earlier != nil && !reuse)
    }

    static func clearStaleSuggestions(_ all: inout [String: MatchResult]) {
        var holders: [String: Set<String>] = [:]
        var suggested: [String: Int] = [:]
        for (key, r) in all {
            if r.status == .matched, let id = r.immichAssetId { holders[id, default: []].insert(key) }
            if let id = r.suggested { suggested[id, default: 0] += 1 }
        }
        for (key, r) in all {
            guard let id = r.suggested else { continue }
            let held = holders[id]?.contains { $0 != key } == true
            if held || suggested[id, default: 0] > 1 {
                all[key]?.suggested = nil
                if r.status == .review { all[key]?.immichLocalDateTime = nil }
            }
        }
    }

    /// Entry order first, then results for assets the export no longer has (kept, not lost).
    static func ordered(_ all: [String: MatchResult], _ entries: [ExportEntry]) -> [MatchResult] {
        var out: [MatchResult] = []
        var used = Set<String>()
        for entry in entries {
            for asset in entry.assets {
                let key = Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)
                if let r = all[key], used.insert(key).inserted { out.append(r) }
            }
        }
        let rest = all.filter { !used.contains($0.key) }.sorted { $0.key < $1.key }.map(\.value)
        return out + rest
    }
}
