import AppleJournalExport
import CryptoKit
import Foundation
import MediaMatcher
import OpenJournalCore

/// The synthetic export in `Fixtures/Export`, copied to a temp folder, with the `matches.json`,
/// `decisions.json` and `run.json` that a match and a review of it would write.
///
/// Asset ids are the labels below. Entries, in export order:
/// 1. `Entries/2026-03-02_River_walk.html` (Monday, March 2, 2026; title "River walk"; the
///    tag-soup body of the BodyMarkdown tests): photo `P1` (sidecar date 2026-03-02T18:00:00Z),
///    live photo `L1` (17:30:00Z), video `V1` (18:10:00Z), map `M1` (visits `Park`/`Lisbon`
///    38.7, -9.14 and `Lisbon` 38.71, -9.15), workout route `W1` (Outdoor Walk, 2.1 km, 2040 s).
/// 2. `Entries/2026-03-03_Quarta.html` (Tuesday, March 3, 2026; untitled): photos `P2`, `P3`,
///    `P4` (2026-03-02T22:00, 22:05, 22:10 UTC), audio `A1` (file `Resources/AUDIO-0001.m4a`,
///    4096 bytes, no sidecar), music `MU1` (Song, Artist, Album), contact `C1` (Ana), state of
///    mind `S1` (Calm, Work).
/// 3. `Entries/2026-03-05_Notes.html` (Thursday, March 5, 2026; title "Notes"): generic map
///    `G1` (no sidecar), an `assetType_hologram` item `X1` (kind `unknown`), motion activity
///    `MA1` (Walking, 5120 steps).
///
/// Matches: `P1`, `L1`, `V1` matched to `im-p1`, `im-l1`, `im-v1` (`P1` also saw `im-p1b`);
/// `P2` review `[im-p2a, im-p2b]`; `P3` review `[im-p3]`, suggested `im-p3`; `P4` unmatched;
/// every other asset skipped. Decisions: `P2` → `im-p2b`; entry 2 moves from 2026-03-03 to
/// 2026-03-02. `run.json`: Immich `https://immich.test`, the export copy.
struct ImportFixture {
    /// The temp folder that holds `export/` and `out/`; `remove()` deletes it.
    let folder: URL
    /// The copy of the export (it holds `Entries` and `Resources`).
    let exportFolder: URL
    /// The out folder (700) with `matches.json`, `decisions.json` and `run.json`.
    let out: URL
    var export: ExportParseResult
    /// `matches.json` as written.
    var matches: MatchFile
    /// The SHA-256 (hex) of `matches.json` as written.
    var matchesSHA: String
    /// `decisions.json` as written.
    var decisions: DecisionsFile

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

enum ImportFixtures {
    static let entry1 = "Entries/2026-03-02_River_walk.html"
    static let entry2 = "Entries/2026-03-03_Quarta.html"
    static let entry3 = "Entries/2026-03-05_Notes.html"
    static let immich = URL(string: "https://immich.test")!
    /// The Markdown of entry 1's body (the tag-soup page of the BodyMarkdown tests).
    static let entry1Body = "- Sun\n- Tea\n\nWe walked **far** today.\n\nFish & chips 2 * 3"

    struct Missing: Error {}

    /// The committed export folder in the test bundle (read only: copy it before a change).
    static func source() throws -> URL {
        guard let url = Bundle.module.url(forResource: "Fixtures/Export", withExtension: nil) else { throw Missing() }
        return url
    }

    /// A fresh temp copy of the export with its out folder.
    static func make() throws -> ImportFixture {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(
            "oj-import-\(UUID().uuidString.lowercased())", isDirectory: true)
        let exportFolder = folder.appendingPathComponent("export", isDirectory: true)
        let out = folder.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.copyItem(at: source(), to: exportFolder)
        try fm.createDirectory(at: out, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let export = try ExportParser.parse(folder: exportFolder)
        let data = try MatchStore.save(MatchFile(config: MatcherConfig(), results: results()), out: out)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let decisions = decisions(sha: sha)
        try DecisionStore.save(decisions, out: out)
        try MatchOptions.recordRun(out: out, immich: immich, config: MatcherConfig(), export: exportFolder)
        let matches = try JSONDecoder().decode(MatchFile.self, from: data)
        return ImportFixture(
            folder: folder, exportFolder: exportFolder, out: out, export: export, matches: matches,
            matchesSHA: sha, decisions: decisions)
    }

    /// The match results, in export asset order.
    static func results() -> [MatchResult] {
        func skipped(_ entry: String, _ id: String) -> MatchResult {
            MatchResult(entryFile: entry, assetId: id, status: .skipped)
        }
        return [
            MatchResult(
                entryFile: entry1, assetId: "P1", status: .matched, immichAssetId: "im-p1", method: .time,
                candidates: ["im-p1b"], timeDiff: 0, file: "Resources/P1.jpeg"),
            MatchResult(
                entryFile: entry1, assetId: "L1", status: .matched, immichAssetId: "im-l1", method: .time,
                timeDiff: 0, file: "Resources/L1.heic"),
            MatchResult(
                entryFile: entry1, assetId: "V1", status: .matched, immichAssetId: "im-v1", method: .time,
                timeDiff: 0, file: "Resources/V1.mov"),
            skipped(entry1, "M1"),
            skipped(entry1, "W1"),
            MatchResult(
                entryFile: entry2, assetId: "P2", status: .review, candidates: ["im-p2a", "im-p2b"],
                timeDiff: 1, file: "Resources/P2.jpeg"),
            MatchResult(
                entryFile: entry2, assetId: "P3", status: .review, candidates: ["im-p3"], file: "Resources/P3.jpeg",
                suggested: "im-p3"),
            MatchResult(
                entryFile: entry2, assetId: "P4", status: .unmatched, note: "no candidates",
                file: "Resources/P4.jpeg"),
            skipped(entry2, "A1"),
            skipped(entry2, "MU1"),
            skipped(entry2, "C1"),
            skipped(entry2, "S1"),
            skipped(entry3, "G1"),
            skipped(entry3, "X1"),
            skipped(entry3, "MA1"),
        ]
    }

    static func decisions(sha: String) -> DecisionsFile {
        DecisionsFile(
            matches: sha,
            media: [MediaDecision(kind: .review, entryFile: entry2, assetId: "P2", immichAssetId: "im-p2b")],
            days: [DayDecision(entryFile: entry2, from: "2026-03-03", to: "2026-03-02")])
    }
}
