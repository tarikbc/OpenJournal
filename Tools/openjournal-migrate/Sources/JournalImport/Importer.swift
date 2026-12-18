import AppleJournalExport
import Foundation
import OpenJournalCore

/// Why a commit run stops. The cases hold no file name or text.
public enum ImporterError: Error, Equatable, Sendable {
    /// The plan has problems: a refused plan never reaches the server.
    case planNotRunnable
    /// An audio file of the export cannot be read, or changed after its entry was built.
    case attachmentUnreadable
    /// The server's feed id is not the one of the last run: it was restored or reset since, and
    /// the import has stored entries before. Nothing is sent: a write now could bring back an
    /// entry the app deleted, or turn an app edit into a conflict copy, when an app has not yet
    /// synced with the restored server. Accept it (`acceptRestoredServer`) only after every app
    /// has synced with the restored server.
    case serverRestored
    /// The builder's ids are not made from the unlocked journal key.
    case idsFromAnotherKey
    /// Two entries of the plan give the same entry id (for example two spellings of one file
    /// name in other Unicode normal forms): nothing is sent.
    case duplicateEntryIds
}

/// The commit run: stores the plan's entries on the OpenJournal server.
///
/// One pull of the whole change feed, then one outcome per entry, in plan order:
///
/// | Server copy of the id | Condition | Outcome |
/// |---|---|---|
/// | none | no record | `created` at revision 1 |
/// | none | record | `uploadedAgain` at record revision + 1 |
/// | deletion | | `deletedInApp`, nothing sent |
/// | does not open | | `cannotOpen`, nothing sent |
/// | entry | `ImportHash` equals the new hash | `unchanged`, record = server revision |
/// | entry | record, `ImportHash` equals the record's hash | `updated` at server revision + 1 |
/// | entry | otherwise (also: no record) | `changedInApp`, nothing sent |
/// | any to write | sealed blob over 1 MiB | `tooLarge`, nothing sent |
/// | any to write | `putEntry` answers `conflict`, or an attachment id holds another file | `conflict` |
///
/// "The new hash" is the hash of the entry built with the state's recorded uploads (so a rerun
/// without an uploader keeps the uploaded links). The outcome is decided first: only an entry
/// to write (created, uploadedAgain, updated) gets its media uploaded (with an uploader, the
/// `.upload` assets without a recorded id), after a size check with stand-in ids. An entry with
/// media to upload gains links, so a server copy equal to it without them is the import's
/// version (also after a lost state): it is updated, not `unchanged`. Then come its attachments
/// (each `exists` is checked against the stored bytes), then the sealed entry. The state is
/// saved after every upload and every entry, so a rerun after a crash at any point never uploads
/// again a file the state records, never duplicates an entry and never overwrites one edited in
/// the app. (A crash between an upload and its state save, a Locked Folder duplicate and a purged
/// trash duplicate send a file again; Immich deduplicates, so it never stores it twice.) A record
/// whose id is not the derived id (another journal key) is ignored.
///
/// Any error other than `conflict` and `tooLarge` stops the run: the state is saved and the
/// error is rethrown (a network error, `unauthorized`, `feedChanged` when a `PUT` answers with
/// another feed id, an uploader error, an `EntryBuildError`).
///
/// Before any call: the plan must be runnable, `builder.ids` must come from `key`, and no two
/// entries may give the same id. Before any write: the state keeps the feed id of the last run.
/// When the pull has another one and the state has a record of a plan entry, the run throws
/// `serverRestored` (nothing uploaded, nothing stored) unless `acceptRestoredServer` is set. A
/// restored server can hold an older version, or none, of an entry an app has edited or deleted
/// since; a write before that app syncs would bring the entry back or make a conflict copy. The
/// first run, and an accepted run, store the feed id.
///
/// With `inputs`, the state records them, and every record stored or adopted carries their
/// `digest` and the entry's `ImportInputs.contentHash` (see `ImportInputs.changes`).
///
/// Progress: `progress` gets a count-only line after every 50 entries ("Imported 150 of 845") and
/// after every 10 files uploaded ("Uploaded 10 files to Immich").
public struct Importer: Sendable {
    private let server: any ImportServer
    private let key: JournalKey
    private let builder: EntryBuilder
    private let uploader: (any MediaUploading)?
    private let out: URL
    private let acceptRestoredServer: Bool
    private let inputs: ImportInputs?
    private let progress: @Sendable (String) -> Void
    private let now: @Sendable () -> Date

    /// `builder.ids` must be made from `key`. `out` is the out folder (it must exist).
    /// `acceptRestoredServer`: continue on a feed id that is not the state's (only after every
    /// app has synced with the restored server).
    public init(
        server: any ImportServer, key: JournalKey, builder: EntryBuilder, uploader: (any MediaUploading)?, out: URL,
        acceptRestoredServer: Bool = false, inputs: ImportInputs? = nil,
        progress: @escaping @Sendable (String) -> Void = { _ in }, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.server = server
        self.key = key
        self.builder = builder
        self.uploader = uploader
        self.out = out
        self.acceptRestoredServer = acceptRestoredServer
        self.inputs = inputs
        self.progress = progress
        self.now = now
    }

    /// A progress line after this many entries, and after this many uploads.
    static let entriesPerLine = 50
    static let uploadsPerLine = 10

    /// The progress line after `done` entries of `total` (counts only).
    public static func importedLine(_ done: Int, of total: Int) -> String { "Imported \(done) of \(total)" }

    /// The progress line after `count` uploaded files (counts only).
    public static func uploadedLine(_ count: Int) -> String { "Uploaded \(count) files to Immich" }

    /// Runs the plan, saves the state after every step and the report at the end, and returns
    /// the report (`mode = .commit`).
    public func commit(_ plan: ImportPlan, state: inout ImportState) async throws -> ImportReport {
        guard plan.isRunnable else { throw ImporterError.planNotRunnable }
        let check = "openjournal-import-key-check"
        guard builder.ids.entryID(sourceFile: check) == ImportIDs(key: key).entryID(sourceFile: check) else {
            throw ImporterError.idsFromAnotherKey
        }
        let wanted = try Self.entryIds(plan, builder.ids)
        let pull = try await server.allChanges(since: 0)
        if state.feedId != pull.feedId {
            let hasRecords = plan.entries.contains { resolved in
                let id = builder.ids.entryID(sourceFile: resolved.entry.sourceFile)
                return state.record(for: resolved.entry.sourceFile)?.id == id
            }
            if state.feedId != nil, hasRecords, !acceptRestoredServer { throw ImporterError.serverRestored }
            state.feedId = pull.feedId
            try state.save(out: out)
        }
        var latest: [UUID: Change] = [:]
        for change in pull.changes where wanted.contains(change.id) {
            if let kept = latest[change.id], kept.seq >= change.seq { continue }
            latest[change.id] = change
        }

        // Saved with the first entry or upload: the issue counts a rerun compares with.
        if let inputs { state.inputs = inputs }

        var tally = ReportTally(mode: .commit, plan: plan)
        var uploads = 0
        for (index, resolved) in plan.entries.enumerated() {
            let id = builder.ids.entryID(sourceFile: resolved.entry.sourceFile)
            let result = try await importEntry(
                resolved, id: id, copy: latest[id].map(classify), feedId: pull.feedId, state: &state,
                uploads: &uploads)
            tally.add(resolved.entry.sourceFile, result.outcome, result.built, extra: result.extra)
            if (index + 1) % Self.entriesPerLine == 0 {
                progress(Self.importedLine(index + 1, of: plan.entries.count))
            }
        }
        try state.save(out: out)
        try tally.report.save(out: out)
        return tally.report
    }

    // MARK: One entry

    private struct EntryResult {
        var outcome: EntryOutcome
        var built: BuiltEntry
        var extra: [ReportItem] = []
    }

    private func importEntry(
        _ resolved: ResolvedEntry, id: UUID, copy: ServerCopy?, feedId: String, state: inout ImportState,
        uploads: inout Int
    ) async throws -> EntryResult {
        let file = resolved.entry.sourceFile
        let record = state.record(for: file).flatMap { $0.id == id ? $0 : nil }
        // The marks of a record this run stores or adopts.
        let mark = inputs?.digest
        let content = try inputs.map { _ in try ImportInputs.contentHash(resolved, builder: builder) }

        var built = try builder.build(resolved, uploaded: state.immichUploads, inTrash: state.trashedKeys)
        var hash = try ImportHash.of(built.entry)
        var step = Self.step(copy: copy, record: record, hash: hash)

        let pending =
            uploader == nil
            ? [] : UploadQueue.pending(resolved, uploaded: state.immichUploads, exportRoot: builder.exportRoot)
        if let uploader, !pending.isEmpty {
            // The entry gains links (a recorded duplicate in the trash is looked up first: it is
            // linked once restored, and uploaded again once purged). A server copy equal to the
            // entry without them is the import's version (also when the state was lost): it is
            // updated.
            if case .adopt(let revision) = step { step = Self.update(revision) }
            if case .skip(let skipped) = step { return EntryResult(outcome: skipped, built: built) }
            // The size first, with stand-in ids as long as Immich ids: the media of an entry that
            // is never sent is never uploaded.
            var probe = state.immichUploads
            for (index, upload) in pending.enumerated() { probe[upload.key] = UploadQueue.placeholder(index + 1) }
            let probed = try builder.build(resolved, uploaded: probe)
            if try sealed(probed.entry, revision: 1).count > OpenJournalLimits.maxEntryBlobBytes {
                return EntryResult(outcome: .tooLarge, built: built)
            }
            for upload in pending {
                if let hidden = state.hiddenDuplicates[upload.key] {
                    // Never uploaded again (that would send the whole file on every rerun): a
                    // read-only lookup only. Still not readable → no change.
                    switch try await uploader.assetState(id: hidden) {
                    case .gone: continue
                    case .inTrash:
                        state.hiddenDuplicates[upload.key] = nil
                        state.trashedDuplicates[upload.key] = hidden
                    case .live:
                        state.hiddenDuplicates[upload.key] = nil
                        state.immichUploads[upload.key] = hidden
                    }
                    try state.save(out: out)
                    continue
                }
                var notFound: String?
                if let trashed = state.trashedDuplicates[upload.key] {
                    // A read-only lookup first: still in the trash → no change, no upload.
                    switch try await uploader.assetState(id: trashed) {
                    case .inTrash: continue
                    case .live:
                        state.trashedDuplicates[upload.key] = nil
                        state.immichUploads[upload.key] = trashed
                        try state.save(out: out)
                        continue
                    case .gone:
                        // Purged from the trash, or where the key cannot read it (the Locked
                        // Folder): upload the file again (below), which tells the two apart.
                        state.trashedDuplicates[upload.key] = nil
                        try state.save(out: out)
                        notFound = trashed
                    }
                }
                let createdAt = builder.uploadDate(for: upload.asset, day: resolved.day)
                let uploaded = try await uploader.upload(file: upload.file, createdAt: createdAt)
                uploads += 1
                if uploads % Self.uploadsPerLine == 0 { progress(Self.uploadedLine(uploads)) }
                switch uploaded {
                case .asset(let immichId): state.immichUploads[upload.key] = immichId
                case .inTrash(let immichId) where immichId == notFound:
                    // Immich still has it, under the same id, where the key cannot read it.
                    state.hiddenDuplicates[upload.key] = immichId
                case .inTrash(let immichId): state.trashedDuplicates[upload.key] = immichId
                }
                try state.save(out: out)
            }
            built = try builder.build(resolved, uploaded: state.immichUploads, inTrash: state.trashedKeys)
            hash = try ImportHash.of(built.entry)
            // Immich can answer an upload with an asset the entry already links (a duplicate).
            if case .entry(let serverHash, let revision)? = copy, serverHash == hash {
                step = .adopt(revision: revision)
            }
        }

        let outcome: EntryOutcome
        let revision: UInt64
        switch step {
        case .skip(let skipped):
            return EntryResult(outcome: skipped, built: built)
        case .adopt(let serverRevision):
            let adopted = ImportState.Record(
                id: id, revision: serverRevision, hash: hash, inputs: mark, content: content)
            if state.record(for: file) != adopted {
                state.setRecord(adopted, for: file)
                try state.save(out: out)
            }
            return EntryResult(outcome: .unchanged, built: built)
        case .write(let writeOutcome, let writeRevision):
            outcome = writeOutcome
            revision = writeRevision
        }

        var entry = built.entry
        if outcome == .updated { entry.updatedAt = now() }
        let blob = try sealed(entry, revision: revision)
        guard blob.count <= OpenJournalLimits.maxEntryBlobBytes else {
            return EntryResult(outcome: .tooLarge, built: built)
        }

        var changed: [ReportItem] = []
        for attachment in built.attachments {
            if try await store(attachment) { continue }
            let asset = resolved.assets.first {
                builder.ids.attachmentID(entryFile: file, assetId: $0.asset.id) == attachment.ref.id
            }
            changed.append(
                ReportItem(
                    entryFile: file, assetId: asset?.asset.id, kind: asset?.asset.kind.rawValue,
                    reason: .attachmentChanged))
        }
        if !changed.isEmpty { return EntryResult(outcome: .conflict, built: built, extra: changed) }

        let result: PutResult
        do {
            result = try await server.putEntry(id: id, revision: revision, blob: blob)
        } catch OpenJournalAPIError.conflict {
            return EntryResult(outcome: .conflict, built: built)
        } catch OpenJournalAPIError.tooLarge {
            return EntryResult(outcome: .tooLarge, built: built)
        }
        state.setRecord(
            ImportState.Record(id: id, revision: revision, hash: hash, inputs: mark, content: content), for: file)
        try state.save(out: out)
        // Another feed id: the server was restored after the pull, so the rest of the pull is
        // stale. This entry is stored; the next run pulls again.
        guard result.feedId == feedId else { throw OpenJournalAPIError.feedChanged }
        return EntryResult(outcome: outcome, built: built)
    }

    /// The plan's entry ids; throws `duplicateEntryIds` when two entries give one id.
    static func entryIds(_ plan: ImportPlan, _ ids: ImportIDs) throws -> Set<UUID> {
        let wanted = Set(plan.entries.map { ids.entryID(sourceFile: $0.entry.sourceFile) })
        guard wanted.count == plan.entries.count else { throw ImporterError.duplicateEntryIds }
        return wanted
    }

    private func sealed(_ entry: Entry, revision: UInt64) throws -> Data {
        try EntryCipher.seal(.entry(entry), id: entry.id, revision: revision, key: key)
    }

    /// Stores one attachment. True when the server holds it: stored now, or already stored with
    /// the same bytes (`exists` on a rerun: an earlier run stored it). False when the id holds
    /// other bytes, or bytes that do not open.
    private func store(_ attachment: PendingAttachment) async throws -> Bool {
        guard let data = try? Data(contentsOf: attachment.file), data.count == attachment.ref.byteCount else {
            throw ImporterError.attachmentUnreadable
        }
        let id = attachment.ref.id
        do {
            try await server.putAttachment(id: id, data: try AttachmentCipher.seal(data, id: id, key: key))
            return true
        } catch OpenJournalAPIError.exists {
            let stored = try await server.attachment(id: id)
            return (try? AttachmentCipher.open(stored, id: id, key: key)) == data
        }
    }

    // MARK: The table

    /// The server copy of an entry id, as the import sees it.
    enum ServerCopy: Equatable {
        case entry(hash: String, revision: UInt64)
        case deleted
        case unreadable
    }

    private func classify(_ change: Change) -> ServerCopy {
        guard let payload = try? EntryCipher.open(change.blob, id: change.id, revision: change.revision, key: key)
        else { return .unreadable }
        switch payload {
        case .deleted: return .deleted
        case .entry(let entry):
            guard let hash = try? ImportHash.of(entry) else { return .unreadable }
            return .entry(hash: hash, revision: change.revision)
        }
    }

    enum Step: Equatable {
        case write(EntryOutcome, revision: UInt64)
        case adopt(revision: UInt64)
        case skip(EntryOutcome)
    }

    /// The outcome table (before the uploads, the size and the server's answer).
    static func step(copy: ServerCopy?, record: ImportState.Record?, hash: String) -> Step {
        switch copy {
        case nil:
            guard let record else { return .write(.created, revision: 1) }
            guard record.revision < lastRevision else { return .skip(.conflict) }
            return .write(.uploadedAgain, revision: record.revision + 1)
        case .deleted?:
            return .skip(.deletedInApp)
        case .unreadable?:
            return .skip(.cannotOpen)
        case .entry(let serverHash, let revision)?:
            if serverHash == hash { return .adopt(revision: revision) }
            guard let record, serverHash == record.hash else { return .skip(.changedInApp) }
            return update(revision)
        }
    }

    /// The highest revision the server stores (a signed 64-bit integer); only a broken server
    /// sends a copy at it, and nothing can be stored above it.
    static let lastRevision = UInt64(Int64.max)

    /// An update of the server copy at `revision`.
    static func update(_ revision: UInt64) -> Step {
        revision < lastRevision ? .write(.updated, revision: revision + 1) : .skip(.conflict)
    }

}

/// The media of an entry to upload: `.upload` assets without a recorded Immich id whose export
/// file exists. (An asset without a file stays `notInImmich`.) It includes the assets recorded as
/// a duplicate in the trash or a hidden one: the importer looks those up first.
enum UploadQueue {
    struct Upload {
        let key: String
        let asset: ExportAsset
        let file: URL
    }

    static func pending(_ resolved: ResolvedEntry, uploaded: [String: String], exportRoot: URL) -> [Upload] {
        var seen: Set<String> = []
        var uploads: [Upload] = []
        for resolvedAsset in resolved.assets {
            guard case .upload = resolvedAsset.action else { continue }
            let asset = resolvedAsset.asset
            let key = AssetRef(entryFile: resolved.entry.sourceFile, assetId: asset.id).key
            guard uploaded[key] == nil, seen.insert(key).inserted, let path = asset.file else { continue }
            let file = exportRoot.appendingPathComponent(path)
            guard
                let attributes = try? FileManager.default.attributesOfItem(
                    atPath: file.resolvingSymlinksInPath().path),
                attributes[.type] as? FileAttributeType == .typeRegular
            else { continue }
            uploads.append(Upload(key: key, asset: asset, file: file))
        }
        return uploads
    }

    /// A stand-in Immich id, one per asset, as long as a real one (36 characters), so a size
    /// check with it gives the size of the real entry.
    static func placeholder(_ number: Int) -> String { String(format: "dry-run-%028d", number) }
}
