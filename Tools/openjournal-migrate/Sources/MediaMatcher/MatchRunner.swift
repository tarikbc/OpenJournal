import AppleJournalExport
import Foundation

/// Where a run is: the chunk just saved and the counts of this run so far.
public struct MatchProgress: Sendable {
    public let chunk: Int
    public let chunks: Int
    public let counts: MatchCounts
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

    /// Matches `entries` of `export`. Results already in `matches.json` are reused (failed
    /// ones are tried again) and keep their Immich assets. Returns every saved result.
    /// On cancellation the finished chunks stay saved and `CancellationError` is thrown.
    public func run(
        _ export: ExportParseResult, entries: [ExportEntry],
        progress: @Sendable (MatchProgress) -> Void
    ) async throws -> [MatchResult] {
        var all = MatchStore.index(try MatchStore.load(out: out))
        var files: [String: URL] = [:]
        for entry in export.entries {
            for asset in entry.assets {
                files[Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)] =
                    asset.file.map { export.root.appendingPathComponent($0) }
            }
        }
        let session = MatchSession()
        for (key, result) in all { session.claim(result, file: files[key]) }

        let parts = Self.chunks(entries, target: chunkSize)
        var done: [MatchResult] = []
        for (i, part) in parts.enumerated() {
            try Task.checkCancellation()
            let results = try await matcher.match(
                part, exportFolder: export.root, probe: probe, already: all, session: session)
            for r in results { all[Matcher.key(entryFile: r.entryFile, assetId: r.assetId)] = r }
            done += results
            try MatchStore.save(Self.ordered(all, export.entries), out: out)
            progress(MatchProgress(chunk: i + 1, chunks: parts.count, counts: MatchCounts(done)))
        }
        return Self.ordered(all, export.entries)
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
