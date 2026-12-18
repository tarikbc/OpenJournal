import Foundation

/// What the import did (or, in a dry run, would do) with one entry.
public enum EntryOutcome: String, Codable, Sendable, CaseIterable {
    /// No server copy and no record: stored at revision 1.
    case created
    /// The server copy is the import's last version (its hash is the record's) and the input
    /// changed: stored at the server revision + 1. (A dry run: the record's hash differs.)
    case updated
    /// The server copy equals the import's version: nothing sent; the record takes the server
    /// revision. (A dry run: the record's hash equals.)
    case unchanged
    /// No server copy, but a record (the server lost it, for example a restore): stored again at
    /// the record revision + 1.
    case uploadedAgain
    /// The server copy is not the import's version (edited in the app, or no record says it is
    /// the import's): kept, nothing sent.
    case changedInApp
    /// The server copy is a deletion: kept, nothing sent.
    case deletedInApp
    /// The server copy does not open with the journal key: kept, nothing sent.
    case cannotOpen
    /// The server refused the revision (an edit came in between), or holds another file under
    /// one of the entry's attachment ids (`attachmentChanged`): nothing sent after that, nothing
    /// retried.
    case conflict
    /// The sealed entry is over `OpenJournalLimits.maxEntryBlobBytes`: nothing sent (checked
    /// before any other step that sends).
    case tooLarge
}

/// `<out>/import-report.json`: the outcome of every entry, the notes about its assets, and counts.
///
/// It holds entry file names (titles) and asset ids, so it lives only in the out folder (mode
/// 600): print `summary` (counts and fixed text only), never the report itself. `description`,
/// `debugDescription` and `dump` show counts only.
public struct ImportReport: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public enum Mode: String, Codable, Sendable { case dryRun, commit }

    public struct EntryResult: Codable, Equatable, Sendable {
        public let entryFile: String
        public let outcome: EntryOutcome

        public init(entryFile: String, outcome: EntryOutcome) {
            self.entryFile = entryFile
            self.outcome = outcome
        }
    }

    public var mode: Mode
    /// Why the plan cannot run (then `entries` and `items` are empty).
    public var problems: [PlanProblem]
    /// Notes about the plan that do not stop it (stale day choices).
    public var warnings: [PlanProblem]
    /// One result per entry, in plan order.
    public var entries: [EntryResult]
    /// The notes about assets of every entry, in plan and asset order.
    public var items: [ReportItem]
    /// Every key is present (0 when none):
    /// - each `EntryOutcome` raw value: entries with that outcome;
    /// - each `ReportReason` raw value: items with that reason;
    /// - `entries`, `problems`, `warnings`, `searchPicksUnchecked`: of the plan;
    /// - `linked`, `places`, `extras`, `attachments`: media refs, places, extras and attachment
    ///   refs of the import's version of every entry (whatever its outcome).
    public var counts: [String: Int]

    public init(
        mode: Mode, problems: [PlanProblem] = [], warnings: [PlanProblem] = [], entries: [EntryResult] = [],
        items: [ReportItem] = [], counts: [String: Int] = [:]
    ) {
        self.mode = mode
        self.problems = problems
        self.warnings = warnings
        self.entries = entries
        self.items = items
        self.counts = counts
    }

    /// The report of a plan that cannot run: its problems, warnings and plan counts; no entry
    /// result and no item (the actions of a refused plan are not final).
    public static func refused(_ plan: ImportPlan, mode: Mode) -> ImportReport {
        ReportTally(mode: mode, plan: plan).report
    }

    public func count(_ outcome: EntryOutcome) -> Int { counts[outcome.rawValue] ?? 0 }
    public func count(_ reason: ReportReason) -> Int { counts[reason.rawValue] ?? 0 }

    /// The keys of `counts` besides the outcomes and the reasons.
    public enum CountKey {
        public static let entries = "entries"
        public static let problems = "problems"
        public static let warnings = "warnings"
        public static let searchPicksUnchecked = "searchPicksUnchecked"
        public static let linked = "linked"
        public static let places = "places"
        public static let extras = "extras"
        public static let attachments = "attachments"
        static let all = [entries, problems, warnings, searchPicksUnchecked, linked, places, extras, attachments]
    }

    public static let fileName = "import-report.json"

    public static func file(out: URL) -> URL { out.appendingPathComponent(fileName) }

    /// Writes the file atomically with mode 600.
    public func save(out: URL) throws {
        let data: Data
        do {
            data = try PrivateFile.encoder.encode(self)
        } catch {
            throw ImportFileError.cannotWrite(Self.fileName)
        }
        try PrivateFile.write(data, to: Self.file(out: out))
    }

    /// The console lines: counts and fixed text only (never a title, a file name or an id).
    public var summary: [String] {
        func n(_ key: String) -> Int { counts[key] ?? 0 }
        var lines: [String] = []
        if !problems.isEmpty {
            lines.append("The import cannot run: \(problems.count) problem(s).")
            lines += Self.kindLines(problems)
        } else {
            switch mode {
            case .dryRun: lines.append("Dry run: nothing was sent. A commit run would do this:")
            case .commit: lines.append("Import finished.")
            }
            lines.append("Entries: \(n(CountKey.entries))")
            // A dry run always shows `updated`: a plain rerun must show `updated: 0`.
            for outcome in EntryOutcome.allCases
            where n(outcome.rawValue) > 0 || (mode == .dryRun && outcome == .updated) {
                lines.append("  \(outcome.rawValue): \(n(outcome.rawValue))\(Self.note(outcome))")
            }
            lines.append(
                "Media links: \(n(CountKey.linked)), places: \(n(CountKey.places)), extras: \(n(CountKey.extras)), "
                    + "attachments: \(n(CountKey.attachments))")
            let reasons = ReportReason.allCases.filter { n($0.rawValue) > 0 }
            if !reasons.isEmpty {
                lines.append("Items not carried in full:")
                for reason in reasons {
                    lines.append("  \(reason.rawValue): \(n(reason.rawValue))\(Self.note(reason))")
                }
            }
            if n(CountKey.searchPicksUnchecked) > 0 {
                lines.append("Picks from \"Show more from Immich\" not checked: \(n(CountKey.searchPicksUnchecked))")
            }
        }
        if !warnings.isEmpty {
            lines.append("Warnings: \(warnings.count)")
            lines += Self.kindLines(warnings)
        }
        lines.append("Details: \(Self.fileName) in the out folder.")
        return lines
    }

    /// One line per problem kind, in order of first appearance.
    private static func kindLines(_ problems: [PlanProblem]) -> [String] {
        var order: [PlanProblem.Kind] = []
        var counts: [PlanProblem.Kind: Int] = [:]
        for problem in problems {
            if counts[problem.kind] == nil { order.append(problem.kind) }
            counts[problem.kind, default: 0] += 1
        }
        return order.map { "  \($0.rawValue): \(counts[$0] ?? 0)" }
    }

    private static func note(_ reason: ReportReason) -> String {
        reason == .duplicateInTrash
            ? " (in the Immich trash or Locked Folder: restore them, or move them out, then run the import again with --upload-unmatched)"
            : ""
    }

    private static func note(_ outcome: EntryOutcome) -> String {
        switch outcome {
        case .created, .updated, .unchanged: ""
        case .uploadedAgain: " (missing on the server: stored again)"
        case .changedInApp:
            " (edited in the app: the app's version stays; it may also mean the state file was lost, see README)"
        case .deletedInApp: " (deleted in the app: stays deleted)"
        case .cannotOpen: " (the server copy does not open: left as is)"
        case .conflict: " (left as is: run the import again later)"
        case .tooLarge: " (not sent)"
        }
    }

    public var description: String {
        "ImportReport(\(mode.rawValue), entries: \(entries.count), items: \(items.count), problems: \(problems.count))"
    }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// Builds a report entry by entry.
struct ReportTally {
    private(set) var report: ImportReport

    init(mode: ImportReport.Mode, plan: ImportPlan) {
        var counts: [String: Int] = [:]
        for outcome in EntryOutcome.allCases { counts[outcome.rawValue] = 0 }
        for reason in ReportReason.allCases { counts[reason.rawValue] = 0 }
        for key in ImportReport.CountKey.all { counts[key] = 0 }
        counts[ImportReport.CountKey.entries] = plan.entries.count
        counts[ImportReport.CountKey.problems] = plan.problems.count
        counts[ImportReport.CountKey.warnings] = plan.warnings.count
        counts[ImportReport.CountKey.searchPicksUnchecked] = plan.searchPicksUnchecked
        report = ImportReport(mode: mode, problems: plan.problems, warnings: plan.warnings, counts: counts)
    }

    /// Adds the outcome of one entry, the items of its build and `extra` items.
    mutating func add(_ entryFile: String, _ outcome: EntryOutcome, _ built: BuiltEntry, extra: [ReportItem] = []) {
        report.entries.append(ImportReport.EntryResult(entryFile: entryFile, outcome: outcome))
        report.counts[outcome.rawValue, default: 0] += 1
        for item in built.items + extra {
            report.items.append(item)
            report.counts[item.reason.rawValue, default: 0] += 1
        }
        report.counts[ImportReport.CountKey.linked, default: 0] += built.entry.media.count
        report.counts[ImportReport.CountKey.places, default: 0] += built.entry.places.count
        report.counts[ImportReport.CountKey.extras, default: 0] += built.entry.extras.count
        report.counts[ImportReport.CountKey.attachments, default: 0] += built.entry.attachments.count
    }
}
