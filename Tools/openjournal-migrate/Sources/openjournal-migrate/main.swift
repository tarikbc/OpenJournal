import AppleJournalExport
import Foundation
import MediaMatcher
import OpenJournalCore

// openjournal-migrate match: finds each journal photo and video in Immich.
// Reads the export and Immich (searches and thumbnails only); writes only to --out.
// Prints counts only: never titles, text, file names or Immich ids.

func say(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

func fail(_ line: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((line + "\n").utf8))
    exit(code)
}

func clock(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds))
    return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
}

func countsLine(_ c: MatchCounts) -> String {
    "matched \(c.matched)  review \(c.review)  unmatched \(c.unmatched)  skipped \(c.skipped)"
}

let options: MatchOptions
do {
    options = try MatchOptions.parse(
        Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment)
    try MatchOptions.prepareOut(options.out)
} catch let error as UsageError {
    fail(error.message, code: 2)
} catch {
    fail(MatchOptions.usage, code: 2)
}
if MatchOptions.looksSynced(options.out) {
    say("Warning: the out folder looks synced. It will hold private photos; use a local folder.")
}

let export: ExportParseResult
do {
    export = try ExportParser.parse(folder: options.export)
} catch {
    fail("No Entries folder in the export folder. Extract the zip first (see README).", code: 1)
}
do {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try encoder.encode(export.issues)
        .write(to: options.out.appendingPathComponent("parse-issues.json"), options: .atomic)
} catch {
    fail("Cannot write to the out folder.", code: 1)
}
let entries = options.limit.map { Array(export.entries.prefix($0)) } ?? export.entries
say(
    "Export: \(export.entries.count) entries, \(export.issues.count) parse issues. Matching \(entries.count) entries."
)

// An ephemeral session: no URL cache, so thumbnails land only in the out folder.
let sessionConfig = URLSessionConfiguration.ephemeral
sessionConfig.urlCache = nil
sessionConfig.httpMaximumConnectionsPerHost = 4
let session = URLSession(configuration: sessionConfig)
let client = ImmichClient(baseURL: options.immich, apiKey: options.apiKey, session: session)
let cache = options.out.appendingPathComponent("cache")
let source = ImmichCandidateSource(client: client)
let comparer = VisionComparer(client: client, cache: cache, session: session)

// Check the key once before a run of hours: one day search, one thumbnail.
if let day = entries.first?.day {
    do {
        let assets = try await source.assets(day: day)
        if let id = assets.first?.id {
            let (_, response) = try await session.data(
                for: client.thumbnailRequest(id: id, size: .thumbnail))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 || status == 403 {
                fail(
                    "Immich refused to send thumbnails (HTTP \(status)). The API key needs the asset.view permission.",
                    code: 1)
            }
        }
    } catch ImmichError.unauthorized {
        fail("Immich refused the API key.", code: 1)
    } catch ImmichError.forbidden {
        fail("Immich refused the search. The API key needs the asset.read permission.", code: 1)
    } catch let error as URLError {
        fail("Cannot reach Immich (URL error \(error.code.rawValue)).", code: 1)
    } catch {
        fail("Immich search failed: \(type(of: error)).", code: 1)
    }
}

let runner = MatchRunner(
    matcher: Matcher(source: source, comparer: comparer, config: MatcherConfig()),
    out: options.out)
let start = Date()
let work = Task {
    try await runner.run(export, entries: entries) { p in
        say(
            "chunk \(p.chunk)/\(p.chunks)  \(countsLine(p.counts))  elapsed \(clock(Date().timeIntervalSince(start)))"
        )
    }
}

// Ctrl-C: stop after the current step (finished chunks are saved). A second Ctrl-C quits now.
signal(SIGINT, SIG_IGN)
let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
var interrupts = 0
interrupt.setEventHandler {
    MainActor.assumeIsolated {
        interrupts += 1
        if interrupts > 1 { exit(130) }
        say("Stopping. Press Ctrl-C again to quit at once.")
        work.cancel()
    }
}
interrupt.resume()

let results: [MatchResult]
switch await work.result {
case .success(let all):
    results = all
case .failure(let error) where error is CancellationError:
    say("Stopped after \(clock(Date().timeIntervalSince(start))). Finished chunks are saved in matches.json.")
    say("Run the same command to continue.")
    exit(130)
case .failure(let error) where error is DecodingError:
    fail("matches.json in the out folder is damaged. Move it away to start again.", code: 1)
case .failure(let error):
    fail("Matching stopped: \(error.localizedDescription)", code: 1)
}
interrupt.cancel()
signal(SIGINT, SIG_DFL)

// The summary and the report cover every saved result of this export.
var known = Set<String>()
for entry in export.entries {
    for asset in entry.assets {
        known.insert(Matcher.key(entryFile: entry.sourceFile, assetId: asset.id))
    }
}
let saved = results.filter {
    known.contains(Matcher.key(entryFile: $0.entryFile, assetId: $0.assetId))
}
let counts = MatchCounts(saved)
let byKey = MatchStore.index(saved)
var undated = 0
for entry in export.entries {
    for asset in entry.assets where asset.sidecar?.date == nil {
        let r = byKey[Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)]
        if let r, r.status != .skipped { undated += 1 }
    }
}

say("Writing the report.")
let report: URL
do {
    report = try await ReportWriter(out: options.out, exportRoot: export.root, cache: cache)
        .write(entries: export.entries, results: saved, parseIssues: export.issues.count)
} catch {
    fail("Cannot write the report: \(error.localizedDescription)", code: 1)
}

say("Done in \(clock(Date().timeIntervalSince(start))).")
say("Assets: \(counts.total)  \(countsLine(counts))")
say(
    "Matched by time \(counts.byTime), by time and picture \(counts.byTimeAndPicture), by picture \(counts.byPicture)"
)
say("No sidecar date: \(undated)")
say("Parse issues: \(export.issues.count) (parse-issues.json)")
say("Report: \(report.path)")
