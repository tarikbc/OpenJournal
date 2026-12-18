import AppleJournalExport
import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore
import Testing

private let e1 = ImportFixtures.entry1
private let e2 = ImportFixtures.entry2
private let e3 = ImportFixtures.entry3

/// The local OpenJournal server that `scripts/e2e.sh import` starts (`OJ_E2E_URL`), and a journal
/// on it. Every invite comes from the server's own `openjournal invite`, through
/// `OJ_E2E_INVITE_CMD`, when a test needs one.
///
/// `OJ_E2E_URL` must be an http address on this Mac (127.0.0.1, localhost or ::1): the real-data
/// test imports the real journal, so any other address fails with a fixed message before any
/// request and before the invite command runs.
enum ImportE2E {
    static let notLoopback =
        "OJ_E2E_URL must be http://127.0.0.1, http://localhost or http://[::1] (a test server on this Mac)"

    /// The address when it is http to a loopback host, else nil.
    static func loopbackURL(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), url.scheme?.lowercased() == "http",
            url.user == nil, url.password == nil, let host = url.host?.lowercased()
        else { return nil }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) ? url : nil
    }

    /// `OJ_E2E_URL`, checked: throws a fixed message when it is not set or not a loopback address.
    static func checkedURL() throws -> URL {
        guard let url = loopbackURL(ProcessInfo.processInfo.environment["OJ_E2E_URL"]) else {
            throw Failed(description: notLoopback)
        }
        return url
    }

    static var isEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["OJ_E2E_URL"] != nil && env["OJ_E2E_INVITE_CMD"] != nil
    }

    /// The recovery key of the journal on the test server, for this test process only: the first
    /// `journal(invite:)` makes the keyring with it, later ones unwrap that keyring with it.
    static let recovery = RecoveryKey.generate()

    /// No cache and no cookies: nothing of the test journal stays on disk.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    struct Failed: Error, CustomStringConvertible {
        let description: String
    }

    /// A device of the journal (as the app would be) and the journal key.
    struct Journal {
        let client: OpenJournalClient
        let key: JournalKey
    }

    /// A new single-use invite of the test server (`e2e.sh invite <work dir>`).
    static func invite() async throws -> String {
        _ = try checkedURL()
        guard let command = ProcessInfo.processInfo.environment["OJ_E2E_INVITE_CMD"] else {
            throw Failed(description: "OJ_E2E_INVITE_CMD is not set")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let output = Pipe()
        process.standardOutput = output
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let code = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard status == 0, !code.isEmpty, !code.contains("\n") else {
            throw Failed(description: "the invite command exited with status \(status)")
        }
        return code
    }

    /// Pairs a device with `invite`, and makes the keyring with `recovery` when the server has none.
    static func journal(invite: String) async throws -> Journal {
        let url = try checkedURL()
        let pair = try await OpenJournalClient(baseURL: url, token: nil, session: session)
            .pair(code: invite, deviceName: "import-e2e-reader")
        let client = OpenJournalClient(baseURL: url, token: pair.token, session: session)
        if let keyring = try await client.keyring() {
            return Journal(client: client, key: try keyring.unwrap(with: recovery))
        }
        let key = JournalKey.generate()
        try await client.createKeyring(try Keyring.wrap(key, with: recovery))
        return Journal(client: client, key: key)
    }

    /// What the runner did outside the process, besides the local server.
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _lines: [String] = []
        private var _prompts: [String] = []
        private var _otherServers = 0
        private var _immichClients = 0

        var lines: [String] { lock.withLock { _lines } }
        var prompts: [String] { lock.withLock { _prompts } }
        /// `connect` calls for a server that is not `OJ_E2E_URL` (they get no client of it).
        var otherServers: Int { lock.withLock { _otherServers } }
        var immichClients: Int { lock.withLock { _immichClients } }

        func say(_ line: String) { lock.withLock { _lines.append(line) } }
        func prompt(_ prompt: String) { lock.withLock { _prompts.append(prompt) } }
        func otherServer() { lock.withLock { _otherServers += 1 } }
        func immichClient() { lock.withLock { _immichClients += 1 } }
    }

    /// The runner's dependencies for the test server: the Keychain in memory, clients of
    /// `OJ_E2E_URL` only, the recovery key typed at the hidden prompt, and no Immich (the search
    /// picks are checked by `lookup`; an Immich client is logged and points nowhere).
    static func dependencies(secrets: MemorySecretStore, lookup: FakeLookup, log: Log) -> ImportDependencies {
        ImportDependencies(
            secrets: secrets,
            connect: { server, token in
                guard let url = try? checkedURL(), MatchOptions.serverKey(server) == MatchOptions.serverKey(url)
                else {
                    log.otherServer()
                    return FakeImportServer()
                }
                return OpenJournalClient(baseURL: url, token: token, session: session)
            },
            immich: { _, _ in
                log.immichClient()
                return ImmichClient(baseURL: URL(string: "https://immich.invalid")!, apiKey: "none", session: session)
            },
            readSecret: { prompt in
                log.prompt(prompt)
                guard prompt == ImportRunner.recoveryPrompt else { throw Failed(description: "unexpected prompt") }
                return recovery.displayText
            },
            say: { log.say($0) },
            lookupOverride: lookup)
    }

    /// Answers each pick from "Show more from Immich" in `decisions` with an asset out of the trash,
    /// of the type of its export asset (a video for a video, an image for anything else).
    static func lookup(decisions: DecisionsFile?, export: ExportParseResult) -> FakeLookup {
        var kinds: [String: AssetKind] = [:]
        for entry in export.entries {
            for asset in entry.assets {
                kinds[Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)] = asset.kind
            }
        }
        let assets = (decisions?.media ?? []).compactMap { decision -> ImmichAsset? in
            guard decision.picked == MediaDecision.searchPick, let id = decision.immichAssetId else { return nil }
            let kind = kinds[Matcher.key(entryFile: decision.entryFile, assetId: decision.assetId)]
            return FakeLookup.asset(id: id, type: kind == .video ? .video : .image)
        }
        return FakeLookup(assets)
    }

    /// The latest server version of each of `ids`, opened with the journal key (nil: does not open).
    static func serverCopies(_ journal: Journal, ids: Set<UUID>) async throws
        -> [UUID: (revision: UInt64, payload: EntryPayload?)]
    {
        var latest: [UUID: Change] = [:]
        for change in try await journal.client.allChanges(since: 0).changes where ids.contains(change.id) {
            if let kept = latest[change.id], kept.seq >= change.seq { continue }
            latest[change.id] = change
        }
        return latest.mapValues { change in
            (
                change.revision,
                try? EntryCipher.open(change.blob, id: change.id, revision: change.revision, key: journal.key)
            )
        }
    }

    /// Stores `payload` as the app would: sealed with the journal key, one revision up.
    static func storeAsApp(_ journal: Journal, _ payload: EntryPayload, id: UUID, revision: UInt64) async throws {
        _ = try await journal.client.putEntry(
            id: id, revision: revision,
            blob: try EntryCipher.seal(payload, id: id, revision: revision, key: journal.key))
    }
}

private func entry(_ copy: (revision: UInt64, payload: EntryPayload?)?) -> Entry? {
    guard case .entry(let entry)? = copy?.payload else { return nil }
    return entry
}

/// The import against the real Go server of `scripts/e2e.sh import`. The tests share that server
/// and its journal, so they run one at a time; each finds its own entries by id.
@Suite(.enabled(if: ImportE2E.isEnabled), .serialized) struct ImportE2ETests {
    @Test func importRoundTrip() async throws {
        let url = try ImportE2E.checkedURL()
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let journal = try await ImportE2E.journal(invite: try await ImportE2E.invite())
        let ids = ImportIDs(key: journal.key)
        let id1 = ids.entryID(sourceFile: e1)
        let id2 = ids.entryID(sourceFile: e2)
        let id3 = ids.entryID(sourceFile: e3)
        let secrets = MemorySecretStore()
        let log = ImportE2E.Log()
        let lookup = ImportE2E.lookup(decisions: f.decisions, export: f.export)
        let invite = try await ImportE2E.invite()
        func run(_ arguments: [String] = []) async throws -> ImportReport {
            let options = try ImportOptions.parse(
                ["import", "--out", f.out.path, "--commit", "--server", url.absoluteString, "--allow-undecided"]
                    + arguments, environment: [:])
            return try await ImportRunner(
                options: options, dependencies: ImportE2E.dependencies(secrets: secrets, lookup: lookup, log: log)
            ).run()
        }

        // Run 1: pairs with the invite, unlocks with the recovery key, stores the three entries.
        let first = try await run(["--invite", invite])
        #expect(first.problems.isEmpty)
        #expect(outcomes(first) == [e1: .created, e2: .created, e3: .created])
        #expect(log.prompts == [ImportRunner.recoveryPrompt])
        #expect(secrets.count == 1)
        var copies = try await ImportE2E.serverCopies(journal, ids: [id1, id2, id3])
        #expect(copies.count == 3)
        #expect(copies.values.allSatisfy { $0.revision == 1 })

        let one = try #require(entry(copies[id1]))
        #expect(one.id == id1)
        #expect(one.day == "2026-03-02")
        #expect(one.title == "River walk")
        #expect(one.body == ImportFixtures.entry1Body)
        #expect(
            one.media == [
                MediaRef(link: .immich(assetId: "im-p1"), type: .photo),
                MediaRef(link: .immich(assetId: "im-l1"), type: .livePhoto),
                MediaRef(link: .immich(assetId: "im-v1"), type: .video),
            ])
        #expect(one.places.count == 2)
        #expect(one.places.allSatisfy { $0.source == .migration })
        #expect(one.extras == [Extra(kind: "workout", text: "Outdoor Walk · 2.1 km · 34 min")])

        let two = try #require(entry(copies[id2]))
        #expect(two.id == id2)
        #expect(two.day == "2026-03-02")
        #expect(two.title == nil)
        #expect(immichIds(of: two) == ["im-p2b"])
        #expect(two.extras.map(\.kind) == ["music", "contact", "mood"])
        let audio = try #require(two.attachments.first)
        #expect(two.attachments.count == 1)
        #expect(audio.kind == "audio")
        #expect(audio.id == ids.attachmentID(entryFile: e2, assetId: "A1"))
        let sealed = try await journal.client.attachment(id: audio.id)
        let bytes = try AttachmentCipher.open(sealed, id: audio.id, key: journal.key)
        #expect(bytes.count == 4096)
        #expect(bytes == (try Data(contentsOf: f.exportFolder.appendingPathComponent("Resources/AUDIO-0001.m4a"))))

        let three = try #require(entry(copies[id3]))
        #expect(three.id == id3)
        #expect(three.createdAt == ISO8601DateFormatter().date(from: "2026-03-06T00:00:00Z"))
        #expect(three.extras.map(\.kind) == ["activity"])

        for (file, stored) in [(e1, one), (e2, two), (e3, three)] {
            #expect(stored.source == "apple-journal:\(file)")
            #expect(stored.timeZone == "America/Sao_Paulo")
        }

        // Run 2: the token in the Keychain is used, not the (spent) invite; nothing changes.
        let second = try await run(["--invite", invite])
        #expect(outcomes(second) == [e1: .unchanged, e2: .unchanged, e3: .unchanged])
        #expect(log.lines.contains("This Mac is already paired with this server: the invite is not used."))
        #expect(secrets.count == 1)
        let again = try await ImportE2E.serverCopies(journal, ids: [id1, id2, id3])
        #expect(Set(again.keys) == [id1, id2, id3])
        #expect(again.values.allSatisfy { $0.revision == 1 })

        // The app edits entry 3 and deletes entry 1; P3 is decided. Run 3 updates only entry 2.
        var edited = three
        edited.body = "Edited in the app."
        edited.updatedAt = Date()
        try await ImportE2E.storeAsApp(journal, .entry(edited), id: id3, revision: 2)
        try await ImportE2E.storeAsApp(journal, .deleted(id: id1, deletedAt: Date()), id: id1, revision: 2)
        try DecisionStore.save(
            DecisionsFile(
                matches: f.matchesSHA,
                media: f.decisions.media + [
                    MediaDecision(kind: .review, entryFile: e2, assetId: "P3", immichAssetId: "im-p3")
                ], days: f.decisions.days), out: f.out)

        let third = try await run()
        #expect(outcomes(third) == [e1: .deletedInApp, e2: .updated, e3: .changedInApp])
        copies = try await ImportE2E.serverCopies(journal, ids: [id1, id2, id3])
        #expect(copies[id1]?.revision == 2)
        if case .deleted(let deletedId, _)? = copies[id1]?.payload {
            #expect(deletedId == id1)
        } else {
            Issue.record("entry 1 is not a deletion on the server")
        }
        #expect(copies[id2]?.revision == 2)
        let updated = try #require(entry(copies[id2]))
        #expect(immichIds(of: updated) == ["im-p2b", "im-p3"])
        #expect(updated.attachments == two.attachments)
        #expect(copies[id3]?.revision == 2)
        #expect(entry(copies[id3])?.body == "Edited in the app.")

        // Run 4: nothing to do; the app's edit and deletion stay.
        let fourth = try await run()
        #expect(outcomes(fourth) == [e1: .deletedInApp, e2: .unchanged, e3: .changedInApp])
        let last = try await ImportE2E.serverCopies(journal, ids: [id1, id2, id3])
        #expect(last[id1]?.revision == 2)
        #expect(last[id2]?.revision == 2)
        #expect(last[id3]?.revision == 2)
        #expect(entry(last[id3])?.body == "Edited in the app.")

        // Only the local server, no Immich, one prompt per run, no private text on the console.
        #expect(log.otherServers == 0)
        #expect(log.immichClients == 0)
        #expect(log.prompts == Array(repeating: ImportRunner.recoveryPrompt, count: 4))
        let secretTexts = [invite, ImportE2E.recovery.displayText, "River walk", "im-p", "Entries/", url.host ?? "-"]
        #expect(!log.lines.contains { line in secretTexts.contains { line.contains($0) } })
    }

    /// The real export into the throwaway server of `scripts/e2e.sh import` (never the user's
    /// server). Runs only with OJ_REAL_EXPORT and OJ_REAL_OUT set. The runner works on a temp copy
    /// of the out folder's files; the search pick is answered by a fake lookup (no Immich call).
    /// It prints counts only, and every failure is a fixed message or a number: no `try`,
    /// `#require` or `#expect` here may fail with a value that holds a path, a title or an id.
    @Test(.enabled(if: RealInputs.isEnabled)) func realExportIntoThrowawayServer() async {
        guard let url = try? ImportE2E.checkedURL() else {
            Issue.record(Comment(rawValue: "REAL " + ImportE2E.notLoopback))
            return
        }
        guard let exportPath = ProcessInfo.processInfo.environment["OJ_REAL_EXPORT"] else {
            Issue.record("REAL OJ_REAL_EXPORT is not set")
            return
        }
        guard let inputs = RealInputs.load() else { return }
        guard let out = RealOutCopy.make() else { return }
        defer { out.remove() }
        let journal: ImportE2E.Journal
        let invite: String
        do {
            journal = try await ImportE2E.journal(invite: try await ImportE2E.invite())
            invite = try await ImportE2E.invite()
        } catch {
            Issue.record("REAL the test journal cannot be set up")
            return
        }
        let exportCount = inputs.export.entries.count
        let secrets = MemorySecretStore()
        let log = ImportE2E.Log()
        let lookup = ImportE2E.lookup(decisions: inputs.decisions, export: inputs.export)
        func run(_ arguments: [String]) async -> ImportReport? {
            do {
                let options = try ImportOptions.parse(
                    [
                        "import", "--out", out.folder.path, "--export", exportPath, "--commit", "--server",
                        url.absoluteString, "--allow-undecided",
                    ] + arguments, environment: [:])
                return try await ImportRunner(
                    options: options, dependencies: ImportE2E.dependencies(secrets: secrets, lookup: lookup, log: log)
                ).run()
            } catch {
                Issue.record(Comment(rawValue: "REAL import stopped: " + ImportMessages.message(for: error)))
                return nil
            }
        }

        // Run 1.
        guard let first = await run(["--invite", invite]) else { return }
        print("REAL import run 1: " + RealOutCopy.countsLine(first))
        let problems = first.problems.count
        let created = first.count(.created)
        let linked = first.counts[ImportReport.CountKey.linked] ?? -1
        let places = first.counts[ImportReport.CountKey.places] ?? -1
        let extras = first.counts[ImportReport.CountKey.extras] ?? -1
        let attachments = first.counts[ImportReport.CountKey.attachments] ?? -1
        #expect(problems == 0)
        #expect(created == exportCount)

        // Every server copy opens with the journal key, and is the entry the builder makes.
        let ids = ImportIDs(key: journal.key)
        guard
            let plan = try? await ImportPlanner.plan(
                export: inputs.export, matches: inputs.matches, matchesSHA: inputs.matchesSHA,
                decisions: inputs.decisions, allowUndecided: true, lookup: lookup, requireLookup: true)
        else {
            Issue.record("REAL plan threw")
            return
        }
        let builder = EntryBuilder(exportRoot: inputs.export.root, timeZone: ImportOptions.defaultTimeZone, ids: ids)
        let wanted = Set(plan.entries.map { ids.entryID(sourceFile: $0.entry.sourceFile) })
        guard let copies = try? await ImportE2E.serverCopies(journal, ids: wanted) else {
            Issue.record("REAL the server feed cannot be read")
            return
        }
        var opened = 0
        var atRevision1 = 0
        var sameAsBuilt = 0
        var expectedDay = 0
        var imported = 0
        var media = 0
        var storedPlaces = 0
        var storedExtras = 0
        var storedAttachments = 0
        var years: [String: Int] = [:]
        for resolved in plan.entries {
            let id = ids.entryID(sourceFile: resolved.entry.sourceFile)
            guard let copy = copies[id], case .entry(let stored)? = copy.payload else { continue }
            opened += 1
            if copy.revision == 1 { atRevision1 += 1 }
            if stored.id == id, stored.day == resolved.day { expectedDay += 1 }
            if stored.source == "apple-journal:" + ImportIDs.nfc(resolved.entry.sourceFile) { imported += 1 }
            media += stored.media.count
            storedPlaces += stored.places.count
            storedExtras += stored.extras.count
            storedAttachments += stored.attachments.count
            years[String(stored.day.prefix(4)), default: 0] += 1
            if let built = try? builder.build(resolved, uploaded: [:]), let a = try? ImportHash.of(built.entry),
                let b = try? ImportHash.of(stored), a == b
            {
                sameAsBuilt += 1
            }
        }
        print(
            "REAL read back: copies=\(copies.count) opened=\(opened) revision1=\(atRevision1) "
                + "sameAsBuilt=\(sameAsBuilt) expectedDay=\(expectedDay) source=\(imported) media=\(media) "
                + "places=\(storedPlaces) extras=\(storedExtras) attachments=\(storedAttachments)")
        print(
            "REAL days per year: "
                + years.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        #expect(copies.count == exportCount)
        #expect(opened == exportCount)
        #expect(atRevision1 == exportCount)
        #expect(sameAsBuilt == exportCount)
        #expect(expectedDay == exportCount)
        #expect(imported == exportCount)
        #expect(media == linked)
        #expect(storedPlaces == places)
        #expect(storedExtras == extras)
        #expect(storedAttachments == attachments)
        #expect(years.values.reduce(0, +) == exportCount)

        // Run 2: the token from the Keychain, no invite; nothing changes.
        guard let second = await run([]) else { return }
        print("REAL import run 2: " + RealOutCopy.countsLine(second))
        let unchanged = second.count(.unchanged)
        let createdAgain = second.count(.created)
        #expect(unchanged == exportCount)
        #expect(createdAgain == 0)
        let revisions = (try? await ImportE2E.serverCopies(journal, ids: wanted))?.values.filter { $0.revision == 1 }
            .count
        #expect(revisions == exportCount)
        let otherServers = log.otherServers
        let immichClients = log.immichClients
        let prompts = log.prompts.count
        let pairedOnce = secrets.count
        #expect(otherServers == 0)
        #expect(immichClients == 0)
        #expect(prompts == 2)
        #expect(pairedOnce == 1)
    }
}

/// The gate that keeps the import E2E tests (and the real journal) on a test server on this Mac.
@Suite struct ImportE2EAddressTests {
    @Test func onlyLoopbackHTTPIsAccepted() {
        for text in ["http://127.0.0.1:52011", "http://localhost:8080", "http://[::1]:9000", "HTTP://LOCALHOST:1"] {
            #expect(ImportE2E.loopbackURL(text) != nil, "\(text)")
        }
        for text in [
            nil, "", "not a url", "https://127.0.0.1:52011", "http://zima.example.com", "http://192.168.1.20:8080",
            "http://10.0.0.1", "http://127.0.0.1.example.com", "http://localhost.example.com",
            "http://127.0.0.1@example.com", "http://user:pass@127.0.0.1:1", "ftp://127.0.0.1", "127.0.0.1:52011",
            "http://[::2]:1",
        ] {
            #expect(ImportE2E.loopbackURL(text) == nil, "\(text ?? "nil")")
        }
    }

    @Test func realDataNeedsTMPDIR() throws {
        #expect(RealInputs.tempRoot(environment: [:]) == nil)
        #expect(RealInputs.tempRoot(environment: ["TMPDIR": ""]) == nil)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("oj-missing-\(UUID().uuidString)")
        #expect(RealInputs.tempRoot(environment: ["TMPDIR": missing.path]) == nil)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("oj-tmpdir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(
            RealInputs.tempRoot(environment: ["TMPDIR": folder.path + "/"])?.standardizedFileURL.path
                == folder.standardizedFileURL.path)
    }
}
