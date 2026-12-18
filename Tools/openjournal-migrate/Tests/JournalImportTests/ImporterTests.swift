import AppleJournalExport
import Foundation
import JournalImport
import OpenJournalCore
import Testing

private let e1 = ImportFixtures.entry1
private let e2 = ImportFixtures.entry2
private let e3 = ImportFixtures.entry3

/// The fixture, its plan (undecided items allowed), a journal key, a São Paulo builder made from
/// that key and an empty fake server. Shared by the importer and the dry-run tests.
struct ImportRig {
    struct ProbeNotExpected: Error {}

    static let serverKey = "https://journal.test"
    static let later = Date(timeIntervalSince1970: 1_800_000_000)

    let f: ImportFixture
    let plan: ImportPlan
    let key: JournalKey
    let builder: EntryBuilder
    let server: FakeImportServer

    var out: URL { f.out }

    static func make() async throws -> ImportRig {
        let f = try ImportFixtures.make()
        let plan = try await ImportPlanner.plan(
            export: f.export, matches: f.matches, matchesSHA: f.matchesSHA, decisions: f.decisions,
            allowUndecided: true, lookup: nil, requireLookup: false, probe: { _ in throw ProbeNotExpected() })
        let key = JournalKey.generate()
        let builder = EntryBuilder(
            exportRoot: f.export.root, timeZone: TimeZone(identifier: "America/Sao_Paulo")!, ids: ImportIDs(key: key))
        return ImportRig(f: f, plan: plan, key: key, builder: builder, server: FakeImportServer())
    }

    func importer(uploader: (any MediaUploading)? = nil, acceptRestoredServer: Bool = false) -> Importer {
        Importer(
            server: server, key: key, builder: builder, uploader: uploader, out: out,
            acceptRestoredServer: acceptRestoredServer, now: { Self.later })
    }

    /// A commit run from the state file (a new state when there is none), as the runner does it.
    func commit(
        _ plan: ImportPlan? = nil, uploader: (any MediaUploading)? = nil, acceptRestoredServer: Bool = false
    ) async throws -> ImportReport {
        var state = try ImportState.load(out: out) ?? ImportState(server: Self.serverKey)
        return try await importer(uploader: uploader, acceptRestoredServer: acceptRestoredServer)
            .commit(plan ?? self.plan, state: &state)
    }

    func savedState() throws -> ImportState? { try ImportState.load(out: out) }

    func loseState() throws { try FileManager.default.removeItem(at: ImportState.file(out: out)) }

    func id(_ file: String) -> UUID { builder.ids.entryID(sourceFile: file) }

    func entry(_ file: String) throws -> ResolvedEntry {
        try #require(plan.entries.first { $0.entry.sourceFile == file })
    }

    /// The plan with `change` applied to the entry `file`.
    func plan(_ file: String, _ change: (ResolvedEntry) -> ResolvedEntry) -> ImportPlan {
        var plan = self.plan
        plan.entries = plan.entries.map { $0.entry.sourceFile == file ? change($0) : $0 }
        return plan
    }

    /// The server copy of `file`'s entry, opened.
    func serverEntry(_ file: String) async throws -> Entry? {
        guard case .entry(let entry)? = try await server.payload(id(file), key: key) else { return nil }
        return entry
    }

    /// The app edits the server copy of `file`: a new body, one revision up.
    func editInApp(_ file: String, body: String = "Edited in the app.") async throws {
        let stored = try #require(await server.entries[id(file)])
        var entry = try #require(await serverEntry(file))
        entry.body = body
        entry.updatedAt = Self.later
        try await server.store(.entry(entry), id: id(file), revision: stored.revision + 1, key: key)
    }

    /// Replaces the body of the export copy's entry page with about `bytes` bytes of text.
    func makeLarge(_ file: String, bytes: Int = 1_200_000) throws {
        let words = String(repeating: "word ", count: bytes / 5)
        let html = """
            <!DOCTYPE html><html><head><meta charset="utf-8"></head><body>
            <div class="pageContainer"><div class="bodyText"><p class="p1"><span class="s1">\(words)</span></p></div></div>
            </body></html>
            """
        try Data(html.utf8).write(to: f.exportFolder.appendingPathComponent(file))
    }
}

func outcomes(_ report: ImportReport) -> [String: EntryOutcome] {
    Dictionary(report.entries.map { ($0.entryFile, $0.outcome) }, uniquingKeysWith: { a, _ in a })
}

func immichIds(of entry: Entry?) -> [String] {
    (entry?.media ?? []).compactMap {
        if case .immich(let id) = $0.link { return id }
        return nil
    }
}

func permissions(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
}

/// Console lines in order (thread-safe).
final class LineLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var all: [String] { lock.withLock { lines } }
}

@Suite struct ImporterTests {
    @Test func progressLinesAreCountsOnly() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        // 120 entries; each of the first 25 has one photo to upload.
        var entries: [ResolvedEntry] = []
        for n in 1...120 {
            let file = "Entries/2026-01-01_Many_\(n).html"
            let html = #"<html><body><div class="bodyText"><p>Day \#(n)</p></div></body></html>"#
            try Data(html.utf8).write(to: rig.f.exportFolder.appendingPathComponent(file))
            var assets: [ResolvedAsset] = []
            if n <= 25 {
                let resource = "Resources/MANY-\(n).jpeg"
                try Data("photo \(n)".utf8).write(to: rig.f.exportFolder.appendingPathComponent(resource))
                let asset = ExportAsset(id: "U\(n)", kind: .photo, file: resource, sidecar: nil)
                assets.append(ResolvedAsset(asset: asset, action: .upload(type: .photo)))
            }
            let entry = ExportEntry(sourceFile: file, day: "2026-01-01", title: nil, assets: assets.map(\.asset))
            entries.append(ResolvedEntry(entry: entry, day: "2026-01-01", assets: assets))
        }
        let log = LineLog()
        let importer = Importer(
            server: rig.server, key: rig.key, builder: rig.builder, uploader: FakeUploader(), out: rig.out,
            progress: { log.append($0) })
        var state = ImportState(server: ImportRig.serverKey)
        let report = try await importer.commit(ImportPlan(entries: entries), state: &state)
        #expect(report.count(.created) == 120)
        #expect(report.count(.uploaded) == 25)
        #expect(
            log.all == [
                "Uploaded 10 files to Immich", "Uploaded 20 files to Immich", "Imported 50 of 120",
                "Imported 100 of 120",
            ])
    }
    @Test func createsEachEntryOnceWithDeterministicId() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let report = try await rig.commit()

        #expect(report.mode == .commit)
        #expect(report.entries.map(\.entryFile) == [e1, e2, e3])
        #expect(report.entries.allSatisfy { $0.outcome == .created })
        let ids = [e1, e2, e3].map(rig.id)
        #expect(await rig.server.putEntryIds == ids)
        #expect(Set(await rig.server.entries.keys) == Set(ids))
        let otherKeyIds = ImportIDs(key: JournalKey.generate())
        for file in [e1, e2, e3] {
            #expect(await rig.server.entries[rig.id(file)]?.revision == 1)
            let stored = try #require(try await rig.serverEntry(file))
            let built = try rig.builder.build(try rig.entry(file), uploaded: [:])
            #expect(stored.id == rig.id(file))
            #expect(stored.id != otherKeyIds.entryID(sourceFile: file))
            #expect(try ImportHash.of(stored) == ImportHash.of(built.entry))
            #expect(stored.updatedAt == stored.createdAt)
        }
        let state = try #require(try rig.savedState())
        #expect(state.server == ImportRig.serverKey)
        #expect(state.feedId == (await rig.server.feedId))
        #expect(state.record(for: e2)?.id == rig.id(e2))
        #expect(state.record(for: e2)?.revision == 1)
        #expect(state.entries.count == 3)
    }

    @Test func rerunIsUnchanged() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit()
        let before = await rig.server.entries
        let puts = await rig.server.count(.putEntry)
        let attachmentPuts = await rig.server.count(.putAttachment)

        let report = try await rig.commit()
        #expect(report.entries.allSatisfy { $0.outcome == .unchanged })
        #expect(report.count(.unchanged) == 3)
        #expect(await rig.server.count(.putEntry) == puts)
        #expect(await rig.server.count(.putAttachment) == attachmentPuts)
        #expect(await rig.server.entries == before)
    }

    @Test func changedInputUpdatesAtNextRevision() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit()
        let decided = rig.plan(e2) { $0.replacing("P3", action: .link(immichAssetId: "im-p3", type: .photo)) }

        let report = try await rig.commit(decided)
        #expect(outcomes(report) == [e1: .unchanged, e2: .updated, e3: .unchanged])
        #expect(await rig.server.entries[rig.id(e2)]?.revision == 2)
        let stored = try #require(try await rig.serverEntry(e2))
        #expect(immichIds(of: stored) == ["im-p2b", "im-p3"])
        #expect(stored.updatedAt == ImportRig.later)
        #expect(stored.createdAt != ImportRig.later)
        #expect(try rig.savedState()?.record(for: e2)?.revision == 2)
        #expect(try rig.savedState()?.record(for: e2)?.hash == ImportHash.of(stored))
        // Once more: the server copy equals the input now.
        #expect(try await rig.commit(decided).entries.allSatisfy { $0.outcome == .unchanged })
    }

    @Test func changedInAppIsSkipped() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit()
        try await rig.editInApp(e3)
        let appVersion = await rig.server.entries[rig.id(e3)]
        let puts = await rig.server.count(.putEntry)
        // The input changes too: the import would update it, but the app's version wins.
        let changed = rig.plan(e3) { $0.with(day: "2026-03-04") }

        let report = try await rig.commit(changed)
        #expect(outcomes(report) == [e1: .unchanged, e2: .unchanged, e3: .changedInApp])
        #expect(await rig.server.entries[rig.id(e3)] == appVersion)
        #expect(await rig.server.entries[rig.id(e3)]?.revision == 2)
        #expect(try await rig.serverEntry(e3)?.body == "Edited in the app.")
        #expect(await rig.server.count(.putEntry) == puts)
        #expect(try rig.savedState()?.record(for: e3)?.revision == 1)
    }

    @Test func deletedInAppIsNotRecreated() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit()
        try await rig.server.store(
            .deleted(id: rig.id(e1), deletedAt: ImportRig.later), id: rig.id(e1), revision: 2, key: rig.key)
        let tombstone = await rig.server.entries[rig.id(e1)]
        let puts = await rig.server.count(.putEntry)
        let changed = rig.plan(e1) { $0.replacing("P1", action: .omit) }

        let report = try await rig.commit(changed)
        #expect(outcomes(report) == [e1: .deletedInApp, e2: .unchanged, e3: .unchanged])
        #expect(await rig.server.entries[rig.id(e1)] == tombstone)
        #expect(await rig.server.count(.putEntry) == puts)
        #expect(try rig.savedState()?.record(for: e1)?.revision == 1)
    }

    @Test func lostStateAdoptsEqualServerCopy() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let decided = rig.plan(e2) { $0.replacing("P3", action: .link(immichAssetId: "im-p3", type: .photo)) }
        _ = try await rig.commit()
        _ = try await rig.commit(decided)  // entry 2 at revision 2
        let before = await rig.server.entries
        let puts = await rig.server.count(.putEntry)
        let recorded = try #require(try rig.savedState())
        try rig.loseState()

        let report = try await rig.commit(decided)
        #expect(report.entries.allSatisfy { $0.outcome == .unchanged })
        #expect(await rig.server.count(.putEntry) == puts)
        #expect(await rig.server.entries == before)
        let adopted = try #require(try rig.savedState())
        #expect(adopted.record(for: e2)?.revision == 2)
        #expect(adopted.entries == recorded.entries)
    }

    @Test func lostStateWithEditedServerCopySkips() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit()
        try await rig.editInApp(e3)
        let appVersion = await rig.server.entries[rig.id(e3)]
        let puts = await rig.server.count(.putEntry)
        try rig.loseState()

        let report = try await rig.commit()
        #expect(outcomes(report) == [e1: .unchanged, e2: .unchanged, e3: .changedInApp])
        #expect(await rig.server.entries[rig.id(e3)] == appVersion)
        #expect(await rig.server.count(.putEntry) == puts)
        let state = try #require(try rig.savedState())
        #expect(state.record(for: e3) == nil)
        #expect(state.entries.count == 2)
    }

    @Test func crashAfterPutIsAdoptedOnRerun() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        await rig.server.fail(.putEntry, call: 1, with: URLError(.networkConnectionLost), afterStoring: true)

        await #expect(throws: URLError.self) { try await rig.commit() }
        #expect(await rig.server.entries.count == 1)
        #expect(try rig.savedState()?.record(for: e1) == nil)

        let report = try await rig.commit()
        #expect(outcomes(report) == [e1: .unchanged, e2: .created, e3: .created])
        let entries = await rig.server.entries
        #expect(entries.count == 3)
        #expect(entries[rig.id(e1)]?.revision == 1)
        #expect(await rig.server.putEntryIds == [rig.id(e1), rig.id(e2), rig.id(e3)])
        #expect(try rig.savedState()?.record(for: e1)?.revision == 1)
    }

    @Test func missingOnServerIsUploadedAgain() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit()
        await rig.server.remove(rig.id(e2))

        let report = try await rig.commit()
        #expect(outcomes(report) == [e1: .unchanged, e2: .uploadedAgain, e3: .unchanged])
        #expect(await rig.server.entries[rig.id(e2)]?.revision == 2)
        let stored = try #require(try await rig.serverEntry(e2))
        #expect(stored.updatedAt == stored.createdAt)
        #expect(try rig.savedState()?.record(for: e2)?.revision == 2)
        // Its attachment was stored by the first run: `exists`, checked, still stored.
        #expect(await rig.server.calls.contains(.attachment(stored.attachments[0].id)))
    }

    @Test func cannotOpenIsSkipped() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let foreign = try EntryCipher.seal(
            .deleted(id: rig.id(e1), deletedAt: ImportRig.later), id: rig.id(e1), revision: 1,
            key: JournalKey.generate())
        await rig.server.storeBlob(foreign, id: rig.id(e1), revision: 1)

        let report = try await rig.commit()
        #expect(outcomes(report) == [e1: .cannotOpen, e2: .created, e3: .created])
        #expect(await rig.server.entries[rig.id(e1)]?.blob == foreign)
        #expect(await rig.server.putEntryIds == [rig.id(e2), rig.id(e3)])
        #expect(try rig.savedState()?.record(for: e1) == nil)
    }

    @Test func conflictOnPutIsReportedNotRetried() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        await rig.server.fail(.putEntry, call: 1, with: OpenJournalAPIError.conflict(currentRevision: 3))

        let report = try await rig.commit()
        #expect(outcomes(report) == [e1: .conflict, e2: .created, e3: .created])
        #expect(await rig.server.putEntryIds == [rig.id(e1), rig.id(e2), rig.id(e3)])
        #expect(await rig.server.entries[rig.id(e1)] == nil)
        #expect(try rig.savedState()?.record(for: e1) == nil)
        #expect(report.count(.conflict) == 1)
    }

    @Test func attachmentsBeforeEntryAndExistsIsStored() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let built = try rig.builder.build(try rig.entry(e2), uploaded: [:])
        let attachment = try #require(built.attachments.first)
        #expect(attachment.ref.id == rig.builder.ids.attachmentID(entryFile: e2, assetId: "A1"))
        // An earlier run stored the attachment, then stopped before the entry.
        let bytes = try Data(contentsOf: attachment.file)
        await rig.server.storeAttachment(
            try AttachmentCipher.seal(bytes, id: attachment.ref.id, key: rig.key), id: attachment.ref.id)

        let report = try await rig.commit()
        #expect(outcomes(report)[e2] == .created)
        let calls = await rig.server.calls
        let put = try #require(calls.firstIndex(of: .putAttachment(attachment.ref.id)))
        let read = try #require(calls.firstIndex(of: .attachment(attachment.ref.id)))
        let entry = try #require(calls.firstIndex(of: .putEntry(rig.id(e2), revision: 1)))
        #expect(put < read && read < entry)
        let stored = try #require(try await rig.serverEntry(e2))
        #expect(stored.attachments == [attachment.ref])
        #expect(stored.attachments[0].byteCount == 4096)
        let sealed = try #require(await rig.server.attachments[attachment.ref.id])
        #expect(try AttachmentCipher.open(sealed, id: attachment.ref.id, key: rig.key) == bytes)
    }

    @Test func storedAttachmentWithOtherBytesIsReported() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let attachmentId = rig.builder.ids.attachmentID(entryFile: e2, assetId: "A1")
        await rig.server.storeAttachment(
            try AttachmentCipher.seal(Data(repeating: 7, count: 100), id: attachmentId, key: rig.key), id: attachmentId)

        let report = try await rig.commit()
        #expect(outcomes(report) == [e1: .created, e2: .conflict, e3: .created])
        #expect(
            report.items.contains(ReportItem(entryFile: e2, assetId: "A1", kind: "audio", reason: .attachmentChanged)))
        #expect(report.count(.attachmentChanged) == 1)
        #expect(await rig.server.entries[rig.id(e2)] == nil)
        #expect(try rig.savedState()?.record(for: e2) == nil)

        // Bytes of the same size but another content: also not the export's file.
        let rig2 = try await ImportRig.make()
        defer { rig2.f.remove() }
        let id2 = rig2.builder.ids.attachmentID(entryFile: e2, assetId: "A1")
        await rig2.server.storeAttachment(
            try AttachmentCipher.seal(Data(repeating: 7, count: 4096), id: id2, key: rig2.key), id: id2)
        #expect(outcomes(try await rig2.commit())[e2] == .conflict)
    }

    @Test func uploadRecordedBeforeEntryPut() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let uploader = FakeUploader()
        await rig.server.fail(.putEntry, call: 2, with: URLError(.networkConnectionLost))

        await #expect(throws: URLError.self) { try await rig.commit(uploader: uploader) }
        #expect(await uploader.names == ["P4"])
        #expect(await uploader.calls.first?.createdAt == ISO8601DateFormatter().date(from: "2026-03-02T22:10:00Z"))
        let p4 = AssetRef(entryFile: e2, assetId: "P4").key
        let saved = try #require(try rig.savedState())
        #expect(saved.immichUploads == [p4: "im-up-P4"])
        #expect(saved.record(for: e1) != nil)
        #expect(saved.record(for: e2) == nil)

        let report = try await rig.commit(uploader: uploader)
        #expect(await uploader.calls.count == 1)
        #expect(outcomes(report) == [e1: .unchanged, e2: .created, e3: .created])
        #expect(immichIds(of: try await rig.serverEntry(e2)) == ["im-p2b", "im-up-P4"])
        #expect(report.items.contains(ReportItem(entryFile: e2, assetId: "P4", kind: "photo", reason: .uploaded)))
    }

    @Test func uploadsOnlyForEntriesToWrite() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        // P1 is not in Immich either: entry 1 and entry 2 each have media to upload.
        let plan = rig.plan(e1) { $0.replacing("P1", action: .upload(type: .photo)) }
        _ = try await rig.commit(plan)
        try await rig.editInApp(e2)
        let uploader = FakeUploader()

        let report = try await rig.commit(plan, uploader: uploader)
        #expect(outcomes(report) == [e1: .updated, e2: .changedInApp, e3: .unchanged])
        #expect(await uploader.names == ["P1"])
        #expect(immichIds(of: try await rig.serverEntry(e1)) == ["im-up-P1", "im-l1", "im-v1"])
        #expect(try rig.savedState()?.immichUploads.count == 1)
        #expect(report.items.contains(ReportItem(entryFile: e2, assetId: "P4", kind: "photo", reason: .notInImmich)))
    }

    @Test func importedCopyGainsUploadsAfterLostState() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit()
        try rig.loseState()
        let uploader = FakeUploader()

        let report = try await rig.commit(uploader: uploader)
        #expect(outcomes(report) == [e1: .unchanged, e2: .updated, e3: .unchanged])
        #expect(await uploader.names == ["P4"])
        #expect(await rig.server.entries[rig.id(e2)]?.revision == 2)
        #expect(immichIds(of: try await rig.serverEntry(e2)) == ["im-p2b", "im-up-P4"])
    }

    @Test func rerunWithoutUploadKeepsUploadedLinks() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit(uploader: FakeUploader())
        #expect(immichIds(of: try await rig.serverEntry(e2)) == ["im-p2b", "im-up-P4"])
        let puts = await rig.server.count(.putEntry)

        let report = try await rig.commit()
        #expect(report.entries.allSatisfy { $0.outcome == .unchanged })
        #expect(await rig.server.count(.putEntry) == puts)
        #expect(immichIds(of: try await rig.serverEntry(e2)) == ["im-p2b", "im-up-P4"])
        #expect(report.count(.uploaded) == 1)
        #expect(report.count(.notInImmich) == 0)
    }

    @Test func unauthorizedStopsAndKeepsState() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        await rig.server.fail(.putEntry, call: 2, with: OpenJournalAPIError.unauthorized)
        var state = ImportState(server: ImportRig.serverKey)

        await #expect(throws: OpenJournalAPIError.unauthorized) {
            try await rig.importer().commit(rig.plan, state: &state)
        }
        #expect(await rig.server.putEntryIds == [rig.id(e1), rig.id(e2)])
        let saved = try #require(try rig.savedState())
        #expect(saved == state)
        #expect(Set(saved.entries.keys) == [e1])
        #expect(!FileManager.default.fileExists(atPath: ImportReport.file(out: rig.out).path))
    }

    @Test func stateAndReportAreMode600() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let report = try await rig.commit()

        #expect(permissions(ImportState.file(out: rig.out)) == 0o600)
        #expect(permissions(ImportReport.file(out: rig.out)) == 0o600)
        #expect(permissions(rig.out) == 0o700)
        let names = try FileManager.default.contentsOfDirectory(atPath: rig.out.path)
        #expect(!names.contains { $0.hasSuffix(".tmp") })
        let saved = try JSONDecoder().decode(ImportReport.self, from: Data(contentsOf: ImportReport.file(out: rig.out)))
        #expect(saved == report)

        // A rerun replaces both files and keeps the mode (also over a file another tool made 644).
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: ImportState.file(out: rig.out).path)
        _ = try await rig.commit()
        #expect(permissions(ImportState.file(out: rig.out)) == 0o600)
        #expect(permissions(ImportReport.file(out: rig.out)) == 0o600)
    }

    @Test func reportListsItemsAndCounts() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        var plan = rig.plan
        plan.warnings = [PlanProblem(kind: .dayDecisionWrongFrom, entryFile: e3)]
        let report = try await rig.commit(plan)

        #expect(report.warnings == plan.warnings)
        #expect(report.problems.isEmpty)
        #expect(
            report.items == [
                ReportItem(entryFile: e2, assetId: "P3", kind: "photo", reason: .undecided),
                ReportItem(entryFile: e2, assetId: "P4", kind: "photo", reason: .notInImmich),
                ReportItem(entryFile: e3, assetId: "G1", kind: "genericMap", reason: .mapWithoutPlaces),
                ReportItem(entryFile: e3, assetId: "X1", kind: "unknown", reason: .unknownKind),
            ])
        var expected: [String: Int] = [:]
        for outcome in EntryOutcome.allCases { expected[outcome.rawValue] = 0 }
        for reason in ReportReason.allCases { expected[reason.rawValue] = 0 }
        expected.merge(
            [
                "created": 3, "undecided": 1, "notInImmich": 1, "mapWithoutPlaces": 1, "unknownKind": 1,
                "entries": 3, "problems": 0, "warnings": 1, "searchPicksUnchecked": 0,
                "linked": 4, "places": 2, "extras": 5, "attachments": 1,
            ], uniquingKeysWith: { _, new in new })
        #expect(report.counts == expected)
        #expect(
            report.summary == [
                "Import finished.",
                "Entries: 3",
                "  created: 3",
                "Media links: 4, places: 2, extras: 5, attachments: 1",
                "Items not carried in full:",
                "  undecided: 1",
                "  notInImmich: 1",
                "  mapWithoutPlaces: 1",
                "  unknownKind: 1",
                "Warnings: 1",
                "  dayDecisionWrongFrom: 1",
                "Details: import-report.json in the out folder.",
            ])
    }

    @Test func summaryAndReportHoldNoPrivateText() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let report = try await rig.commit(uploader: FakeUploader())
        let state = try #require(try rig.savedState())
        let summary = report.summary.joined(separator: "\n")
        let privateText =
            [e1, e2, e3, "River walk", "Notes", "Quarta", "Sun", "Tea", "walked", "Fish", "Quiet", "im-", "P1", "A1"]
            + [ImportRig.serverKey] + state.entries.values.map(\.hash)
        for text in privateText { #expect(!summary.contains(text)) }
        #expect("\(report)".hasPrefix("ImportReport(commit"))
        #expect(!"\(state)".contains("River") && !"\(state)".contains(state.entries.values.first!.hash))
        var dumped = ""
        dump(state, to: &dumped)
        #expect(!dumped.contains("River"))
        // The unkeyed hashes stay in the state file: never in the report.
        let reportText = try String(contentsOf: ImportReport.file(out: rig.out), encoding: .utf8)
        for hash in state.entries.values.map(\.hash) { #expect(!reportText.contains(hash)) }
    }

    @Test func oversizeEntryIsNotSent() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let plan = rig.plan(e1) { $0.replacing("P1", action: .upload(type: .photo)) }
        try rig.makeLarge(e1)
        let uploader = FakeUploader()

        let report = try await rig.commit(plan, uploader: uploader)
        #expect(outcomes(report) == [e1: .tooLarge, e2: .created, e3: .created])
        #expect(await uploader.names == ["P4"])
        #expect(await rig.server.putEntryIds == [rig.id(e2), rig.id(e3)])
        #expect(try rig.savedState()?.record(for: e1) == nil)

        // Without an uploader: an entry with an audio attachment, too large, sends nothing at all.
        let rig2 = try await ImportRig.make()
        defer { rig2.f.remove() }
        try rig2.makeLarge(e2)
        let report2 = try await rig2.commit()
        #expect(outcomes(report2) == [e1: .created, e2: .tooLarge, e3: .created])
        #expect(await rig2.server.putEntryIds == [rig2.id(e1), rig2.id(e3)])
        #expect(await rig2.server.count(.putAttachment) == 0)
    }

    @Test func refusedPlanMakesNoCall() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        var plan = rig.plan
        plan.problems = [PlanProblem(kind: .undecided, entryFile: e2, assetId: "P3")]

        await #expect(throws: ImporterError.planNotRunnable) { try await rig.commit(plan) }
        #expect(await rig.server.calls.isEmpty)
        #expect(try rig.savedState() == nil)
    }

    @Test func recordOfAnotherKeyIsIgnored() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        var state = ImportState(server: ImportRig.serverKey)
        let other = ImportIDs(key: JournalKey.generate()).entryID(sourceFile: e1)
        state.setRecord(ImportState.Record(id: other, revision: 4, hash: "00"), for: e1)
        try state.save(out: rig.out)

        let report = try await rig.commit()
        #expect(outcomes(report)[e1] == .created)
        #expect(await rig.server.entries[rig.id(e1)]?.revision == 1)
        #expect(try rig.savedState()?.record(for: e1)?.id == rig.id(e1))
    }

    @Test func restoredServerDuringRunStops() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        await rig.server.changeFeedId(onPutEntry: 1, to: String(repeating: "b", count: 32))

        await #expect(throws: OpenJournalAPIError.feedChanged) { try await rig.commit() }
        #expect(await rig.server.putEntryIds == [rig.id(e1)])
        #expect(try rig.savedState()?.record(for: e1)?.revision == 1)
        #expect(try rig.savedState()?.feedId == String(repeating: "a", count: 32))

        // The next run sees the new feed id: it holds every write until the restore is accepted.
        await #expect(throws: ImporterError.serverRestored) { try await rig.commit() }
        #expect(await rig.server.putEntryIds == [rig.id(e1)])
        let report = try await rig.commit(acceptRestoredServer: true)
        #expect(outcomes(report) == [e1: .unchanged, e2: .created, e3: .created])
        #expect(try rig.savedState()?.feedId == String(repeating: "b", count: 32))
    }

    @Test func restoredBetweenRunsHoldsWrites() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit()
        let snapshot = await rig.server.entries
        let oldFeed = await rig.server.feedId
        // The phone deletes entry 1 and edits entry 3; then the server goes back to the snapshot
        // taken before (entry 2 was not in it yet).
        let tombstone = EntryPayload.deleted(id: rig.id(e1), deletedAt: ImportRig.later)
        try await rig.server.store(tombstone, id: rig.id(e1), revision: 2, key: rig.key)
        try await rig.editInApp(e3)
        let appEdit = try #require(await rig.server.entries[rig.id(e3)])
        var restored = snapshot
        restored[rig.id(e2)] = nil
        let newFeed = String(repeating: "c", count: 32)
        await rig.server.restore(restored, feedId: newFeed)
        let callsBefore = await rig.server.calls.count
        let stateBefore = try Data(contentsOf: ImportState.file(out: rig.out))
        // Entry 2 has media to upload: the hold comes before any upload too.
        let uploader = FakeUploader()

        await #expect(throws: ImporterError.serverRestored) { try await rig.commit(uploader: uploader) }
        #expect(await rig.server.calls.dropFirst(callsBefore) == [.allChanges(since: 0)])
        #expect(await uploader.calls.isEmpty)
        #expect(await rig.server.entries == restored)
        #expect(try Data(contentsOf: ImportState.file(out: rig.out)) == stateBefore)
        #expect(try rig.savedState()?.feedId == oldFeed)

        // The phone syncs with the restored server (it pushes its deletion and its edit again);
        // then the import is accepted and goes on by the normal rules.
        try await rig.server.store(tombstone, id: rig.id(e1), revision: 2, key: rig.key)
        await rig.server.storeBlob(appEdit.blob, id: rig.id(e3), revision: appEdit.revision)
        let report = try await rig.commit(uploader: uploader, acceptRestoredServer: true)
        #expect(outcomes(report) == [e1: .deletedInApp, e2: .uploadedAgain, e3: .changedInApp])
        #expect(await uploader.names == ["P4"])
        #expect(await rig.server.entries[rig.id(e1)]?.revision == 2)
        #expect(await rig.server.entries[rig.id(e3)]?.blob == appEdit.blob)
        #expect(await rig.server.entries[rig.id(e3)]?.revision == 2)
        #expect(try await rig.serverEntry(e3)?.body == "Edited in the app.")
        #expect(try rig.savedState()?.feedId == newFeed)
        // Accepted once: the next run goes on without the option.
        #expect(try await rig.commit(uploader: uploader).entries.count == 3)
    }

    @Test func restoredServerWithoutRecordsContinues() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        try ImportState(server: ImportRig.serverKey, feedId: String(repeating: "d", count: 32)).save(out: rig.out)

        let report = try await rig.commit()
        #expect(report.entries.allSatisfy { $0.outcome == .created })
        #expect(try rig.savedState()?.feedId == (await rig.server.feedId))
    }

    @Test func builderFromAnotherKeyIsRefused() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let other = EntryBuilder(
            exportRoot: rig.builder.exportRoot, timeZone: rig.builder.timeZone,
            ids: ImportIDs(key: JournalKey.generate()))
        var state = ImportState(server: ImportRig.serverKey)
        let importer = Importer(server: rig.server, key: rig.key, builder: other, uploader: nil, out: rig.out)

        await #expect(throws: ImporterError.idsFromAnotherKey) { try await importer.commit(rig.plan, state: &state) }
        #expect(await rig.server.calls.isEmpty)
        #expect(try rig.savedState() == nil)
    }

    @Test func duplicateEntryIdsAreRefused() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let first = try rig.entry(e3)
        let nfc = "Entries/2026-03-05_Caf\u{00E9}.html"
        let nfd = "Entries/2026-03-05_Cafe\u{0301}.html"
        #expect(nfc == nfd && !nfc.utf8.elementsEqual(nfd.utf8))
        func copy(named name: String) -> ResolvedEntry {
            ResolvedEntry(
                entry: ExportEntry(
                    sourceFile: name, day: first.entry.day, title: first.entry.title, assets: first.entry.assets),
                day: first.day, assets: first.assets)
        }
        var plan = rig.plan
        plan.entries += [copy(named: nfc), copy(named: nfd)]

        await #expect(throws: ImporterError.duplicateEntryIds) { try await rig.commit(plan) }
        #expect(await rig.server.calls.isEmpty)
        #expect(try rig.savedState() == nil)
        #expect(throws: ImporterError.duplicateEntryIds) {
            try DryRunner.run(plan, builder: rig.builder, state: nil, uploadUnmatched: false)
        }
    }

    @Test func stateFileRoundTripAndDamage() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "oj-state-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(try ImportState.load(out: folder) == nil)
        let id = UUID()
        var state = ImportState(server: ImportRig.serverKey, feedId: "ff", immichUploads: ["k": "im-1"])
        state.setRecord(ImportState.Record(id: id, revision: 3, hash: "ab"), for: "Entries/Cafe\u{0301}.html")
        try state.save(out: folder)
        let loaded = try #require(try ImportState.load(out: folder))
        #expect(loaded == state)
        #expect(loaded.record(for: "Entries/Caf\u{00E9}.html")?.revision == 3)
        let text = try String(contentsOf: ImportState.file(out: folder), encoding: .utf8)
        #expect(text.contains(id.uuidString.lowercased()))
        #expect(text.contains("\"schema\" : 1"))
        #expect(text.contains("Entries/Caf\u{00E9}.html".precomposedStringWithCanonicalMapping))

        let file = ImportState.file(out: folder)
        try Data(text.replacingOccurrences(of: "\"schema\" : 1", with: "\"schema\" : 2").utf8).write(to: file)
        #expect(throws: ImportFileError.damaged("import-state.json")) { try ImportState.load(out: folder) }
        try Data("{".utf8).write(to: file)
        #expect(throws: ImportFileError.damaged("import-state.json")) { try ImportState.load(out: folder) }

        let missing = folder.appendingPathComponent("gone", isDirectory: true)
        #expect(throws: ImportFileError.cannotWrite("import-state.json")) { try state.save(out: missing) }
    }
}
