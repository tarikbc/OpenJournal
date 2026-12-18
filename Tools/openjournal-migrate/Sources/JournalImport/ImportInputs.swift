import AppleJournalExport
import CryptoKit
import Foundation

/// The inputs of an import run besides the export itself: the SHA-256 of `matches.json` and of
/// `decisions.json`, the time zone, and the parse-issue counts of the export.
///
/// A commit run records them (`ImportState.inputs`) and marks every record it stores or adopts
/// with `digest` and the entry's `contentHash`. So a rerun can tell a change of the user's choices
/// (other decisions, another time zone: entries are `updated`, as asked) from a change of the
/// export (a new export, or one with files missing): there, entries would silently lose links,
/// places or audio, with nothing in the console but `updated`. `changes` lists such a rerun's
/// problems; the runner refuses it (a dry run too) unless `--allow-content-change` is given.
public struct ImportInputs: Codable, Equatable, Sendable {
    public var matchesSHA: String
    /// Nil when there is no `decisions.json`.
    public var decisionsSHA: String?
    /// The IANA id.
    public var timeZone: String
    /// `ParseIssue.Kind` raw value → the number of issues of that kind.
    public var exportIssues: [String: Int]

    public init(matchesSHA: String, decisionsSHA: String?, timeZone: String, exportIssues: [String: Int]) {
        self.matchesSHA = matchesSHA
        self.decisionsSHA = decisionsSHA
        self.timeZone = timeZone
        self.exportIssues = exportIssues
    }

    public init(matchesSHA: String, decisionsSHA: String?, timeZone: TimeZone, issues: [ParseIssue]) {
        var counts: [String: Int] = [:]
        for issue in issues { counts[issue.kind.rawValue, default: 0] += 1 }
        self.init(
            matchesSHA: matchesSHA, decisionsSHA: decisionsSHA, timeZone: timeZone.identifier, exportIssues: counts)
    }

    /// SHA-256 (hex) of the bytes of a file, as recorded here.
    public static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The mark of the records a run stores: SHA-256 (hex) of `matches|decisions|time zone` (the
    /// export's issue counts are not part of it).
    public var digest: String {
        Self.sha256(Data("\(matchesSHA)|\(decisionsSHA ?? "none")|\(timeZone)".utf8))
    }

    /// The `ImportHash` of the entry built without any uploaded or trashed link: what the export
    /// and the choices give, whatever Immich holds. A later upload does not change it.
    public static func contentHash(_ resolved: ResolvedEntry, builder: EntryBuilder) throws -> String {
        try ImportHash.of(builder.build(resolved, uploaded: [:]).entry)
    }

    /// A file in `Entries` that is not a page (`nonHTMLFile`): not part of any entry, so more of
    /// them is no sign of a changed export.
    static let ignoredIssue = ParseIssue.Kind.nonHTMLFile.rawValue

    /// Why a run with these inputs must not write without `--allow-content-change`, in this order:
    /// - `exportIssuesGrew` (once): the export has more parse issues of some kind than at the last
    ///   commit run (for example `missingMediaFile`: files of the export are gone), `nonHTMLFile`
    ///   aside;
    /// - `contentChanged` (one per entry): the entry's record was stored with these same inputs
    ///   (`digest`), yet the entry built now differs from it (`contentHash`).
    /// A record of other inputs (the user changed a choice or the time zone since) is not compared.
    /// The builder's ids may come from any key.
    public func changes(_ plan: ImportPlan, builder: EntryBuilder, state: ImportState?) throws -> [PlanProblem] {
        guard let state else { return [] }
        var problems: [PlanProblem] = []
        if let last = state.inputs,
            exportIssues.contains(where: { kind, count in
                kind != Self.ignoredIssue && count > (last.exportIssues[kind] ?? 0)
            })
        {
            problems.append(PlanProblem(kind: .exportIssuesGrew))
        }
        let mark = digest
        for resolved in plan.entries {
            let file = resolved.entry.sourceFile
            guard let record = state.record(for: file), record.inputs == mark, let stored = record.content else {
                continue
            }
            if try Self.contentHash(resolved, builder: builder) != stored {
                problems.append(PlanProblem(kind: .contentChanged, entryFile: file))
            }
        }
        return problems
    }
}
