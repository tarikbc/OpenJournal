import AppleJournalExport
import CryptoKit
import Foundation
import OpenJournalCore

/// `openjournal-migrate review --out <folder> [--export <folder>] [--immich <url>] [--no-open]`.
public struct ReviewOptions: Sendable {
    public var out: URL
    /// The extracted export; nil to use the one the last match recorded in `run.json`.
    public var export: URL?
    /// The Immich address; when given it must be the one the match run recorded.
    public var immich: URL?
    /// Open the page in the default browser.
    public var open: Bool
    /// From `IMMICH_API_KEY` only, for large previews. Never printed, never written.
    public var apiKey: String?

    public static let usage = """
        Usage: openjournal-migrate review --out <folder> [--export <folder>] [--immich <url>] [--no-open]
        Set IMMICH_API_KEY for large Immich previews; without it the review shows small thumbnails.
        """

    public static func parse(_ arguments: [String], environment: [String: String]) throws -> ReviewOptions {
        guard arguments.first == "review" else { throw UsageError(usage) }
        var values: [String: String] = [:]
        var open = true
        var rest = arguments.dropFirst()
        while let arg = rest.popFirst() {
            if arg == "--no-open" {
                open = false
                continue
            }
            let name: String
            let value: String
            if let eq = arg.firstIndex(of: "="), arg.hasPrefix("--") {
                name = String(arg[..<eq])
                value = String(arg[arg.index(after: eq)...])
            } else {
                guard let next = rest.popFirst() else { throw UsageError("\(arg) needs a value.\n\(usage)") }
                name = arg
                value = next
            }
            guard ["--out", "--export", "--immich"].contains(name) else {
                throw UsageError("Unknown option \(name).\n\(usage)")
            }
            values[name] = value
        }
        guard let out = values["--out"], !out.isEmpty else { throw UsageError(usage) }
        if let e = values["--export"], e.isEmpty { throw UsageError(usage) }
        var immich: URL?
        if let text = values["--immich"] {
            guard let url = MatchOptions.immichAddress(text) else { throw UsageError(MatchOptions.badImmich) }
            immich = url
        }
        func folder(_ path: String) -> URL {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        let key = (environment["IMMICH_API_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return ReviewOptions(
            out: folder(out), export: values["--export"].map(folder), immich: immich, open: open,
            apiKey: key.isEmpty ? nil : key)
    }
}

extension ReviewOptions: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "ReviewOptions(out: \(out.path), export: \(export?.path ?? "from run.json"), open: \(open), "
            + "immich: \(immich?.absoluteString ?? "from run.json"), apiKey: \(apiKey == nil ? "none" : "<redacted>"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(
            self,
            children: [
                "out": out, "export": export as Any, "immich": immich as Any, "open": open,
                "apiKey": apiKey == nil ? "none" : "<redacted>",
            ])
    }
}

/// Everything the review needs, read from the out folder of a match run. Reads `matches.json`
/// and never changes it; keeps a copy of it under `cache/review/` (by its SHA-256), and writes
/// `decisions.json` only to carry choices over from one made for an earlier `matches.json`.
public struct ReviewSetup: Sendable {
    public let state: ReviewState
    public let export: ExportParseResult
    /// The Immich server of the match run (from `run.json`, or `--immich` when it is the same),
    /// when the API key may be sent to it; nil otherwise.
    public let immich: URL?
    /// Why there is no `immich`, as a line to print (without the address).
    public let immichProblem: String?
    /// The SHA-256 of `matches.json`.
    public let matches: String
    /// Lines to print (no titles, names or ids).
    public let notes: [String]
    /// The results of `matches.json`.
    let results: [MatchResult]

    public static func prepare(_ options: ReviewOptions) throws -> ReviewSetup {
        let out = options.out
        let matchesURL = MatchStore.file(out: out)
        guard let data = try? Data(contentsOf: matchesURL) else {
            throw UsageError("No matches.json in the out folder. Run match first (see README).")
        }
        let file: MatchFile
        do {
            guard let loaded = try MatchStore.load(out: out) else { throw CocoaError(.fileNoSuchFile) }
            file = loaded
        } catch {
            throw UsageError("matches.json in the out folder is damaged. Run match again.")
        }
        guard file.schema == MatchFile.currentSchema, file.matcherVersion >= 4 else {
            throw UsageError(
                "matches.json was made by an older version of the tool. Run match again first: it reuses the downloads, so it is faster.")
        }
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()

        guard let exportFolder = try options.export ?? MatchOptions.recordedExport(out: out) else {
            throw UsageError("Give --export <folder>: the extracted Apple Journal export.")
        }
        let export: ExportParseResult
        do {
            export = try ExportParser.parse(folder: exportFolder)
        } catch {
            throw UsageError("No Entries folder in the export folder. Give --export <folder>: the extracted export.")
        }

        let loaded: DecisionStore.Loaded
        do {
            loaded = try DecisionStore.load(out: out, matches: sha)
        } catch {
            throw UsageError("decisions.json in the out folder is damaged. Move it away to start again.")
        }
        var notes: [String] = []
        var decisions = loaded.decisions
        do {
            // A copy of this matches.json, so a later run can tell which questions stayed the same.
            try DecisionStore.keepSnapshot(data, sha: sha, out: out)
            if !loaded.sameMatches {
                let previous = loaded.previousMatches
                    .flatMap { DecisionStore.snapshot(sha: $0, out: out) }
                    .flatMap { try? JSONDecoder().decode(MatchFile.self, from: $0) }?.results
                decisions = DecisionStore.fitting(loaded.decisions, previous: previous, results: file.results)
                try DecisionStore.save(decisions, out: out)
                notes.append(
                    "decisions.json was made for an earlier matches.json: kept \(decisions.media.count) of "
                        + "\(loaded.decisions.media.count) photo choices that still ask the same question; "
                        + "day answers are asked again. The old file is \(loaded.backup?.lastPathComponent ?? "kept").")
            }
        } catch {
            throw UsageError("Cannot write to the out folder.")
        }
        // The key goes only to the server of the match run, and only under the rule of match.
        let recorded = try MatchOptions.recordedServer(out: out)
        var immich: URL?
        var problem: String?
        if let given = options.immich {
            if let recorded, MatchOptions.serverKey(given) != MatchOptions.serverKey(recorded) {
                throw UsageError(
                    "This out folder was made with another Immich server. Give the address you gave to match, or leave out --immich.")
            }
            immich = given
        } else if let recorded {
            immich = MatchOptions.immichAddress(recorded.absoluteString)
            if immich == nil {
                problem =
                    "The Immich address in run.json is not https (or http to this Mac), so the key is not sent: Immich pictures show as small thumbnails."
            }
        } else {
            problem = "No Immich address in run.json: Immich pictures show as small thumbnails."
        }
        let state = ReviewState(entries: export.entries, results: file.results, decisions: decisions)
        return ReviewSetup(
            state: state, export: export, immich: immich, immichProblem: problem, matches: sha,
            notes: notes, results: file.results)
    }

    /// `state` with third-party media read by the probe, as the matcher reads it, so such an item
    /// is a video only when its file is one (`prepare` reads no file and takes them as photos).
    public func probingVideos(
        probe: (URL) async throws -> MediaInfo = { try await MediaProbe.probe($0) }
    ) async -> ReviewState {
        let videos = await ReviewState.probeVideos(
            entries: export.entries, results: results, root: export.root, probe: probe)
        guard !videos.isEmpty else { return state }
        return ReviewState(entries: export.entries, results: results, decisions: state.decisions, probedVideos: videos)
    }

    /// The client for the previews: nil without a key or without an address the key may go to.
    public func client(apiKey: String?, session: URLSession) -> ImmichClient? {
        guard let apiKey, let immich else { return nil }
        return ImmichClient(baseURL: immich, apiKey: apiKey, session: session)
    }
}
