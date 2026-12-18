import Foundation
import OpenJournalCore

/// The dry run: what a commit run would do, from the plan and the local state only.
///
/// It is synchronous and makes no OpenJournal or Immich call: it takes the `server` and the
/// `uploader` (the commit run's dependencies) only so that a caller that holds them can pass them
/// and a test can show that neither is used. It writes nothing; the caller saves the report.
///
/// Every entry is built with the state's recorded uploads (as a commit run does) and, with
/// `uploadUnmatched`, a stand-in id for each asset still to upload (one per asset, so those count
/// as `uploaded`; without it they count as `notInImmich`). An asset the state records as a
/// duplicate in the Immich trash (or a hidden one, in the Locked Folder) gets no stand-in: it counts as `duplicateInTrash`, its last known
/// state (a commit run with an uploader looks it up and links it if the user restored it). Every
/// entry is sealed with a throwaway key to check its size. Outcomes: over the size limit →
/// `tooLarge`; no record → `created`; the record's hash equals → `unchanged`; else `updated`. The
/// builder's ids may come from any key:
/// `ImportHash` does not depend on them. Two entries that give one id throw
/// `ImporterError.duplicateEntryIds`, as in a commit run.
public enum DryRunner {
    public static func run(
        _ plan: ImportPlan, builder: EntryBuilder, state: ImportState?, uploadUnmatched: Bool,
        server: (any ImportServer)? = nil, uploader: (any MediaUploading)? = nil
    ) throws -> ImportReport {
        guard plan.isRunnable else { return .refused(plan, mode: .dryRun) }
        _ = try Importer.entryIds(plan, builder.ids)
        let key = JournalKey.generate()
        var uploaded = state?.immichUploads ?? [:]
        let inTrash = state?.trashedKeys ?? []
        var placeholders = 0
        var tally = ReportTally(mode: .dryRun, plan: plan)
        for resolved in plan.entries {
            if uploadUnmatched {
                for upload in UploadQueue.pending(resolved, uploaded: uploaded, exportRoot: builder.exportRoot)
                where !inTrash.contains(upload.key) {
                    placeholders += 1
                    uploaded[upload.key] = UploadQueue.placeholder(placeholders)
                }
            }
            let built = try builder.build(resolved, uploaded: uploaded, inTrash: inTrash)
            let hash = try ImportHash.of(built.entry)
            let blob = try EntryCipher.seal(.entry(built.entry), id: built.entry.id, revision: 1, key: key)
            let outcome: EntryOutcome
            if blob.count > OpenJournalLimits.maxEntryBlobBytes {
                outcome = .tooLarge
            } else if let record = state?.record(for: resolved.entry.sourceFile) {
                outcome = record.hash == hash ? .unchanged : .updated
            } else {
                outcome = .created
            }
            tally.add(resolved.entry.sourceFile, outcome, built)
        }
        return tally.report
    }
}
