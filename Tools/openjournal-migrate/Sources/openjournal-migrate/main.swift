import AppleJournalExport
import Foundation
import MediaMatcher
import OpenJournalCore

// openjournal-migrate match: finds each journal photo and video in Immich.
// openjournal-migrate review: see ReviewCommand.swift.
// openjournal-migrate import: see ImportCommand.swift.
// openjournal-migrate places: see PlacesCommand.swift.
// Reads the export and Immich (searches and thumbnails only); writes only to --out.
// Prints counts only: never titles, text, file names or Immich ids.

/// Keeps the Mac from idle sleep while the tool runs. Ended on every way out.
var activity: (any NSObjectProtocol)?

@MainActor func endActivity() {
    if let a = activity {
        ProcessInfo.processInfo.endActivity(a)
        activity = nil
    }
}

func say(_ line: String) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}

@MainActor func fail(_ line: String, code: Int32) -> Never {
    endActivity()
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

if CommandLine.arguments.dropFirst().first == "review" {
    await ReviewCommand.run(Array(CommandLine.arguments.dropFirst()))
}
if CommandLine.arguments.dropFirst().first == "import" {
    await ImportCommand.run(Array(CommandLine.arguments.dropFirst()))
}
if CommandLine.arguments.dropFirst().first == "places" {
    await PlacesCommand.run(Array(CommandLine.arguments.dropFirst()))
}

let options: MatchOptions
do {
    options = try MatchOptions.parse(
        Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment)
    try MatchOptions.prepareOut(options.out)
    try MatchOptions.checkServer(out: options.out, immich: options.immich)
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

activity = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiated, .idleSystemSleepDisabled], reason: "Matching journal media")

// An ephemeral session: no URL cache, so thumbnails land only in the out folder.
let sessionConfig = URLSessionConfiguration.ephemeral
sessionConfig.urlCache = nil
sessionConfig.httpMaximumConnectionsPerHost = 4
let session = URLSession(configuration: sessionConfig)
let client = ImmichClient(baseURL: options.immich, apiKey: options.apiKey, session: session)
let cache = options.out.appendingPathComponent("cache")
let source = ImmichCandidateSource(client: client)
let comparer = VisionComparer(client: client, cache: cache, session: session)

// Check the address and the key once before a run of hours: one day search, one thumbnail.
if let day = entries.first?.day,
    let problem = await Preflight.check(day: day, source: source, client: client, session: session)
{
    fail(problem, code: 1)
}
let config = MatcherConfig()
do {
    try MatchOptions.recordRun(
        out: options.out, immich: options.immich, config: config, export: export.root)
} catch {
    fail("Cannot write to the out folder.", code: 1)
}

let runner = MatchRunner(
    matcher: Matcher(source: source, comparer: comparer, config: config), out: options.out)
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
        if interrupts > 1 {
            endActivity()
            exit(130)
        }
        say("Stopping. Press Ctrl-C again to quit at once.")
        work.cancel()
    }
}
interrupt.resume()

let run: MatchRun
switch await work.result {
case .success(let outcome):
    run = outcome
case .failure(let error) where error is CancellationError:
    endActivity()
    say("Stopped after \(clock(Date().timeIntervalSince(start))). Finished chunks are saved in matches.json.")
    say("Run the same command to continue.")
    exit(130)
case .failure(let error) where error is ImmichRefusedError:
    // Finished chunks are saved in matches.json; the same command continues after the fix.
    fail(ImmichRefusedError.message, code: 1)
case .failure(let error) where error is DecodingError:
    fail("matches.json in the out folder is damaged. Move it away to start again.", code: 1)
case .failure(let error):
    fail("Matching stopped: \(error.localizedDescription)", code: 1)
}
interrupt.cancel()
signal(SIGINT, SIG_DFL)

// The summary and the report cover every saved result of this export.
let summary = RunSummary(
    export: export, results: run.results,
    missingThumbnails: VisionComparer.missingThumbnails(cache: cache).count,
    rescoredAll: run.rescoredAll)

say("Writing the report.")
let report: URL
do {
    report = try await ReportWriter(
        out: options.out, exportRoot: export.root, cache: cache, config: config)
        .write(entries: export.entries, results: summary.results, parseIssues: summary.parseIssues)
} catch {
    fail("Cannot write the report: \(error.localizedDescription)", code: 1)
}
endActivity()

say("Done in \(clock(Date().timeIntervalSince(start))).")
for line in summary.lines { say(line) }
say("Report: \(report.path)")
say("One-click review of the uncertain items and the day fixes:")
say("  openjournal-migrate review --out \(options.out.path)")
