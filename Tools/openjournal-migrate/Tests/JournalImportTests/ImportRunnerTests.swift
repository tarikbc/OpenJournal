import AppleJournalExport
import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore
import Testing

private let e1 = ImportFixtures.entry1
private let e2 = ImportFixtures.entry2
private let e3 = ImportFixtures.entry3
private let serverURL = "https://journal.test"
private let commitArgs = ["--commit", "--server", serverURL, "--allow-undecided"]
private let deviceService = "OpenJournal import device"
private let pickId = "0f0e0d0c-0b0a-4908-8706-050403020100"
/// Invite codes as `openjournal invite` makes them (8 Crockford Base32 characters).
private let invite = "ABCD-EFGH"
private let invite2 = "JKMN-PQRS"

/// The fixture's out folder and a runner over fakes: the fake server (with a keyring for one
/// recovery key), the Keychain in memory, scripted answers to the hidden prompts, and a log of
/// every console line, connection and Immich key.
final class RunnerRig: @unchecked Sendable {
    struct NoAnswer: Error {}

    let f: ImportFixture
    let server: FakeImportServer
    let secrets = MemorySecretStore()
    let recovery = RecoveryKey.generate()
    let key = JournalKey.generate()
    /// The Immich that clients made by the runner talk to (default: 500 to everything).
    var immichHandler: UploadStub.Handler = { _ in UploadReply(status: 500, body: "{}") }
    var lookup: (any AssetLookup)?

    private let lock = NSLock()
    private var answers: [String] = []
    private var _prompts: [String] = []
    private var _lines: [String] = []
    private var _connections: [String] = []
    private var _immichKeys: [String] = []

    init(keyring: Bool = true) throws {
        f = try ImportFixtures.make()
        server = FakeImportServer(keyring: keyring ? try Keyring.wrap(key, with: recovery) : nil)
    }

    var recoveryText: String { recovery.displayText }
    var prompts: [String] { lock.withLock { _prompts } }
    var lines: [String] { lock.withLock { _lines } }
    /// `server|token` of each `connect` (`nil` for no token).
    var connections: [String] { lock.withLock { _connections } }
    var immichKeys: [String] { lock.withLock { _immichKeys } }

    var dependencies: ImportDependencies {
        ImportDependencies(
            secrets: secrets,
            connect: { [self] server, token in
                lock.withLock { _connections.append("\(server.absoluteString)|\(token ?? "nil")") }
                return self.server
            },
            immich: { [self] _, key in
                lock.withLock { _immichKeys.append(key) }
                return UploadStub.client(apiKey: key, immichHandler).client
            },
            readSecret: { [self] prompt in
                try lock.withLock {
                    _prompts.append(prompt)
                    guard !answers.isEmpty else { throw NoAnswer() }
                    return answers.removeFirst()
                }
            },
            say: { [self] line in lock.withLock { _lines.append(line) } },
            lookupOverride: lookup)
    }

    func options(_ arguments: [String], environment: [String: String] = [:]) throws -> ImportOptions {
        try ImportOptions.parse(["import", "--out", f.out.path] + arguments, environment: environment)
    }

    @discardableResult
    func run(_ arguments: [String], answers: [String] = [], environment: [String: String] = [:]) async throws
        -> ImportReport
    {
        lock.withLock { self.answers = answers }
        return try await ImportRunner(options: options(arguments, environment: environment), dependencies: dependencies)
            .run()
    }

    func savedReport() throws -> ImportReport {
        try JSONDecoder().decode(ImportReport.self, from: Data(contentsOf: ImportReport.file(out: f.out)))
    }

    /// Writes `decisions.json` for the fixture's `matches.json` with `media` and the fixture's days.
    func decide(_ media: [MediaDecision]) throws {
        try DecisionStore.save(DecisionsFile(matches: f.matchesSHA, media: media, days: f.decisions.days), out: f.out)
    }

    func remove() { f.remove() }
}

private func review(_ assetId: String, _ immich: String?, picked: String? = nil) -> MediaDecision {
    MediaDecision(kind: .review, entryFile: e2, assetId: assetId, immichAssetId: immich, picked: picked)
}

@Suite struct ImportRunnerTests {
    // MARK: Before any server call

    @Test func refusesBeforePairing() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        var stale = rig.f.decisions
        stale.matches = String(repeating: "0", count: 64)
        try DecisionStore.save(stale, out: rig.f.out)

        await #expect(throws: ImportRunError.refused(problems: 1)) {
            try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        }
        #expect(rig.connections.isEmpty)
        #expect(await rig.server.calls.isEmpty)
        #expect(await rig.server.pairings.isEmpty)
        #expect(rig.prompts.isEmpty)
        #expect(rig.secrets.count == 0)
        let report = try rig.savedReport()
        #expect(report.mode == .commit)
        #expect(report.problems.map(\.kind) == [.decisionsForOtherMatches])
        #expect(report.entries.isEmpty)
        #expect(rig.lines.contains("The import cannot run: 1 problem(s)."))
        #expect(rig.lines.contains("  decisionsForOtherMatches: 1"))
        #expect(rig.lines.contains { $0.contains("open review once") })
        #expect(try ImportState.load(out: rig.f.out) == nil)
    }

    @Test func refusalListComesBeforeTheLookup() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        // P2 open (undecided), P3 picked from "Show more from Immich"; Immich does not answer.
        try rig.decide([review("P3", pickId, picked: MediaDecision.searchPick)])
        let lookup = FakeLookup(failure: URLError(.notConnectedToInternet))
        rig.lookup = lookup

        for arguments in [["--commit", "--server", serverURL, "--invite", invite], []] {
            await #expect(throws: ImportRunError.refused(problems: 1)) { try await rig.run(arguments) }
        }
        #expect(await lookup.calls.isEmpty)
        #expect(rig.connections.isEmpty)
        #expect(rig.lines.contains("  undecided: 1"))
        #expect(rig.lines.contains { $0.contains("--allow-undecided") })
    }

    @Test func searchPickNeedsTheLookupForACommit() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try rig.decide([review("P2", "im-p2b"), review("P3", pickId, picked: MediaDecision.searchPick)])

        // No IMMICH_API_KEY and no lookup: a commit refuses, a dry run counts the pick unchecked.
        await #expect(throws: ImportRunError.refused(problems: 1)) {
            try await rig.run(commitArgs + ["--invite", invite])
        }
        #expect(try rig.savedReport().problems.map(\.kind) == [.searchPickUnchecked])
        #expect(rig.lines.contains { $0.hasPrefix("Set IMMICH_API_KEY") })
        #expect(rig.connections.isEmpty)
        let dry = try await rig.run(["--allow-undecided"])
        #expect(dry.counts[ImportReport.CountKey.searchPicksUnchecked] == 1)

        // Immich away or the key refused: a commit stops before any server call.
        let failures: [(any Error, ImportRunError)] = [
            (URLError(.timedOut), .immichUnreachable), (ImmichError.unauthorized, .immichKeyRefused),
            (ImmichError.forbidden, .immichKeyRefused),
        ]
        for (error, expected) in failures {
            rig.lookup = FakeLookup(failure: error)
            await #expect(throws: expected) { try await rig.run(commitArgs + ["--invite", invite]) }
            // The dry run goes on with the pick unchecked, and says why.
            let unchecked = try await rig.run(["--allow-undecided"])
            #expect(unchecked.counts[ImportReport.CountKey.searchPicksUnchecked] == 1)
        }
        #expect(rig.connections.isEmpty)
        #expect(rig.lines.contains { $0.hasPrefix("Immich did not answer") })
        #expect(rig.lines.contains { $0.hasPrefix("Immich refused IMMICH_API_KEY") })

        // With the lookup: checked once, then stored.
        let lookup = FakeLookup([FakeLookup.asset(id: pickId)])
        rig.lookup = lookup
        let report = try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        #expect(await lookup.calls == [pickId])
        #expect(report.counts[ImportReport.CountKey.searchPicksUnchecked] == 0)
        #expect(outcomes(report)[e2] == .created)
    }

    @Test func readKeyGoesOnlyToTheMatchServer() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try rig.decide([review("P2", "im-p2b"), review("P3", pickId, picked: MediaDecision.searchPick)])
        rig.immichHandler = { request in
            request.method == "GET"
                ? UploadReply(
                    status: 200,
                    body: #"{"id":"\#(pickId)","type":"IMAGE","localDateTime":"2026-03-02T22:05:00.000Z","#
                        + #""fileCreatedAt":"2026-03-02T22:05:00.000Z","checksum":"c","isTrashed":false}"#)
                : UploadReply(status: 500, body: "{}")
        }
        let report = try await rig.run(["--allow-undecided"], environment: ["IMMICH_API_KEY": "read-key"])
        #expect(rig.immichKeys == ["read-key"])
        #expect(report.counts[ImportReport.CountKey.searchPicksUnchecked] == 0)

        // --immich must be the address of the match run.
        await #expect(throws: UsageError.self) {
            try await rig.run(["--allow-undecided", "--immich", "https://other.test"])
        }
        try await rig.run(["--allow-undecided", "--immich", "https://immich.test/"])
    }

    @Test func dryRunNeedsNoServer() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        let report = try await rig.run(["--allow-undecided"])
        #expect(report.mode == .dryRun)
        #expect(outcomes(report) == [e1: .created, e2: .created, e3: .created])
        #expect(rig.connections.isEmpty)
        #expect(rig.prompts.isEmpty)
        #expect(await rig.server.calls.isEmpty)
        #expect(rig.secrets.count == 0)
        #expect(try rig.savedReport() == report)
        #expect(try ImportState.load(out: rig.f.out) == nil)
        #expect(rig.lines.first == "Dry run: nothing was sent. A commit run would do this:")
        // A dry run always shows `updated`, also at 0.
        #expect(rig.lines.contains("  updated: 0"))
        #expect(rig.lines.last?.contains("--commit --server") == true)

        // --upload-unmatched in a dry run counts the uploads; still no call.
        let uploads = try await rig.run(["--allow-undecided", "--upload-unmatched"])
        #expect(uploads.count(.uploaded) == 1)
        #expect(rig.connections.isEmpty)
        #expect(rig.immichKeys.isEmpty)
    }

    @Test func outFolderIs700() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.f.out.path)
        try await rig.run(["--allow-undecided"])
        #expect(permissions(rig.f.out) == 0o700)
        #expect(permissions(ImportReport.file(out: rig.f.out)) == 0o600)
    }

    @Test func missingAndDamagedFilesAreReported() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try Data("{".utf8).write(to: ImportState.file(out: rig.f.out))
        await #expect(throws: ImportRunError.damagedFile("import-state.json")) {
            try await rig.run(["--allow-undecided"])
        }
        try FileManager.default.removeItem(at: ImportState.file(out: rig.f.out))

        try Data("[1,".utf8).write(to: DecisionStore.file(out: rig.f.out))
        await #expect(throws: ImportRunError.damagedFile("decisions.json")) { try await rig.run([]) }
        try FileManager.default.removeItem(at: DecisionStore.file(out: rig.f.out))

        await #expect(throws: ImportRunError.noExport) {
            try await rig.run(["--export", rig.f.folder.appendingPathComponent("nothing").path])
        }

        try Data("{}".utf8).write(to: MatchStore.file(out: rig.f.out))
        await #expect(throws: ImportRunError.damagedFile("matches.json")) { try await rig.run([]) }
        try FileManager.default.removeItem(at: MatchStore.file(out: rig.f.out))
        await #expect(throws: ImportRunError.noMatches) { try await rig.run([]) }
        #expect(rig.connections.isEmpty)
    }

    // MARK: Pairing and the device token

    @Test func pairsWithInviteAndStoresToken() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        let report = try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])

        #expect(await rig.server.pairings == ["\(invite)|Mac import"])
        #expect(try rig.secrets.read(service: deviceService, account: serverURL) == "fake-token")
        #expect(rig.connections == ["\(serverURL)|nil", "\(serverURL)|fake-token"])
        #expect(rig.prompts == ["Recovery key: "])
        #expect(report.mode == .commit)
        #expect(outcomes(report) == [e1: .created, e2: .created, e3: .created])
        #expect(try rig.savedReport() == report)
        #expect(try ImportState.load(out: rig.f.out)?.server == serverURL)
        #expect(rig.lines.contains { $0.contains("openjournal revoke 0123456789abcdef0123456789abcdef") })
        #expect(rig.lines.contains("Import finished."))
        #expect(rig.lines.contains("The device token stays in the Keychain (OpenJournal import device) for a rerun."))
        // P3 undecided, P4 not in Immich, X1 of a kind the import cannot carry: the export stays,
        // and so do the device and the token, for the rerun that is still needed.
        #expect(
            rig.lines.suffix(2) == [
                "Keep the export folder: 3 items are stored nowhere else (see import-report.json)",
                "Check the journal in the app. Keep the device and the token for the next run: revoke every \"Mac import\" device and delete the token only when a run says the export can be deleted.",
            ])
        #expect(!rig.lines.contains { $0.contains("delete the export folder") })
        #expect(!rig.lines.contains { $0.contains("delete-generic-password") })
    }

    @Test func exportDeleteAdviceOnlyWhenNothingIsLeft() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try rig.decide([
            review("P2", "im-p2b"), review("P3", "im-p3"),
            MediaDecision(kind: .omit, entryFile: e2, assetId: "P4", immichAssetId: nil),
            MediaDecision(kind: .omit, entryFile: e3, assetId: "X1", immichAssetId: nil),
        ])
        let report = try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        #expect(ImportRunner.keptOnlyInExport(report) == 0)
        // First the export, then the device and the token.
        #expect(
            rig.lines.suffix(2) == [
                "Every item is stored on the server or in Immich. Check the journal in the app, then delete the export folder and the out folder.",
                "Then revoke every \"Mac import\" device on the server (openjournal devices, then openjournal revoke <id> for each) and delete the device token: security delete-generic-password -s \"OpenJournal import device\"",
            ])
        #expect(!rig.lines.contains { $0.hasPrefix("Keep the export folder") })
        #expect(!rig.lines.contains { $0.contains("Keep the device") })
    }

    @Test func keptOnlyInExportCountsWhatOnlyTheExportHolds() {
        let kept = [
            "notInImmich", "duplicateInTrash", "undecided", "attachmentTooLarge", "unknownKind", "tooLarge", "conflict",
            "cannotOpen",
        ]
        let notKept = [
            "created", "updated", "unchanged", "uploadedAgain", "changedInApp", "deletedInApp", "uploaded", "omitted",
            "duplicateLink", "duplicateAssetId", "mapWithoutPlaces", "badCoordinates", "noDetails", "missingFile",
            "attachmentChanged",
        ]
        #expect(
            Set(kept + notKept) == Set(ReportReason.allCases.map(\.rawValue) + EntryOutcome.allCases.map(\.rawValue)))
        for key in kept {
            #expect(ImportRunner.keptOnlyInExport(ImportReport(mode: .commit, counts: [key: 2])) == 2, "\(key)")
        }
        for key in notKept {
            #expect(ImportRunner.keptOnlyInExport(ImportReport(mode: .commit, counts: [key: 2])) == 0, "\(key)")
        }
        let all = Dictionary(uniqueKeysWithValues: (kept + notKept).map { ($0, 1) })
        #expect(ImportRunner.keptOnlyInExport(ImportReport(mode: .commit, counts: all)) == kept.count)
    }

    @Test func storedTokenIsReused() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])

        let second = try await rig.run(commitArgs, answers: [rig.recoveryText])
        #expect(await rig.server.pairings.count == 1)
        #expect(rig.connections.last == "\(serverURL)|fake-token")
        #expect(outcomes(second) == [e1: .unchanged, e2: .unchanged, e3: .unchanged])

        // An invite next to a stored token is not used.
        try await rig.run(commitArgs + ["--invite", invite2], answers: [rig.recoveryText])
        #expect(await rig.server.pairings.count == 1)
        #expect(rig.lines.contains("This Mac is already paired with this server: the invite is not used."))
    }

    @Test func interruptedRunAfterPairingReusesToken() async throws {
        // Stopped after pairing: by three wrong recovery keys, or by a server without a keyring.
        for noKeyring in [false, true] {
            let rig = try RunnerRig(keyring: !noKeyring)
            defer { rig.remove() }
            let wrong = (0..<3).map { _ in RecoveryKey.generate().displayText }
            await #expect(throws: noKeyring ? ImportRunError.noKeyring : .recoveryKeyRejected) {
                try await rig.run(commitArgs + ["--invite", invite], answers: wrong)
            }
            #expect(await rig.server.pairings.count == 1)
            #expect(try rig.secrets.read(service: deviceService, account: serverURL) == "fake-token")
            if noKeyring { await rig.server.setKeyring(try Keyring.wrap(rig.key, with: rig.recovery)) }

            // The rerun needs no new invite: the token is still in the Keychain.
            let report = try await rig.run(commitArgs, answers: [rig.recoveryText])
            #expect(await rig.server.pairings.count == 1)
            #expect(outcomes(report) == [e1: .created, e2: .created, e3: .created])
        }
    }

    @Test func failedKeychainWriteSaysNothingContrary() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        rig.secrets.failWrites(with: SecretStoreError.keychain(-25308))
        let report = try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        #expect(outcomes(report)[e1] == .created)
        #expect(rig.lines.contains("The device token cannot be kept in the Keychain: a later run needs a new invite."))
        #expect(!rig.lines.contains { $0.contains("stays in the Keychain") })
        #expect(!rig.lines.contains { $0.contains("the token") || $0.contains("delete-generic-password") })
        #expect(rig.lines.last == ImportRunner.keepDeviceWithoutToken)
        #expect(rig.secrets.count == 0)

        // Nothing left only in the export: the devices are revoked, with no token to delete.
        try rig.decide([
            review("P2", "im-p2b"), review("P3", "im-p3"),
            MediaDecision(kind: .omit, entryFile: e2, assetId: "P4", immichAssetId: nil),
            MediaDecision(kind: .omit, entryFile: e3, assetId: "X1", immichAssetId: nil),
        ])
        try await rig.run(commitArgs + ["--invite", invite2], answers: [rig.recoveryText])
        #expect(
            rig.lines.suffix(2) == [
                ImportRunner.deleteExport,
                "Then revoke every \"Mac import\" device on the server (openjournal devices, then openjournal revoke <id> for each).",
            ])
    }

    @Test func needsInviteWithoutToken() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        await #expect(throws: ImportRunError.needsInvite) { try await rig.run(commitArgs, answers: [rig.recoveryText]) }
        #expect(rig.connections.isEmpty)
        #expect(await rig.server.calls.isEmpty)
        #expect(rig.prompts.isEmpty)
    }

    @Test func badInviteIsReported() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        await rig.server.fail(.pair, call: 1, with: OpenJournalAPIError.invalidInvite)
        await rig.server.fail(.pair, call: 2, with: OpenJournalAPIError.pairingLocked)
        for _ in 0..<2 {
            await #expect(throws: ImportRunError.inviteRejected) {
                try await rig.run(commitArgs + ["--invite", "WRNG-0000"], answers: [rig.recoveryText])
            }
        }
        #expect(rig.secrets.count == 0)
        #expect(await rig.server.count(.keyring) == 0)
        #expect(rig.prompts.isEmpty)
    }

    @Test func unauthorizedDeletesToken() async throws {
        // Refused at the keyring, and refused in the middle of the commit.
        for kind in [FakeImportServer.Kind.keyring, .allChanges] {
            let rig = try RunnerRig()
            defer { rig.remove() }
            try rig.secrets.write("old-token", service: deviceService, account: serverURL)
            await rig.server.fail(kind, with: OpenJournalAPIError.unauthorized)
            await #expect(throws: ImportRunError.deviceRevoked) {
                try await rig.run(commitArgs, answers: [rig.recoveryText])
            }
            #expect(try rig.secrets.read(service: deviceService, account: serverURL) == nil)
            #expect(rig.secrets.deleted == ["\(deviceService)|\(serverURL)"])
            #expect(await rig.server.count(.putEntry) == 0)
        }
    }

    @Test func serverMismatchRefused() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try ImportState(server: "https://other.test").save(out: rig.f.out)
        await #expect(throws: ImportRunError.serverMismatch) {
            try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        }
        #expect(rig.connections.isEmpty)
        #expect(await rig.server.pairings.isEmpty)
        #expect(rig.prompts.isEmpty)
    }

    // MARK: Unlocking

    @Test func noKeyringRefused() async throws {
        let rig = try RunnerRig(keyring: false)
        defer { rig.remove() }
        await #expect(throws: ImportRunError.noKeyring) {
            try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        }
        #expect(ImportMessages.message(ImportRunError.noKeyring) == "Set up the journal in the app first.")
        #expect(rig.prompts.isEmpty)
        #expect(await rig.server.calls == [.pair, .keyring])
    }

    @Test func wrongRecoveryKeyAsksThreeTimes() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        let others = (0..<4).map { _ in RecoveryKey.generate().displayText }
        await #expect(throws: ImportRunError.recoveryKeyRejected) {
            try await rig.run(commitArgs + ["--invite", invite], answers: others)
        }
        #expect(rig.prompts == Array(repeating: "Recovery key: ", count: 3))
        #expect(
            rig.lines.filter { $0 == "This recovery key does not open the journal on this server." }.count == 3)
        #expect(await rig.server.count(.allChanges) == 0)
        #expect(await rig.server.count(.putEntry) == 0)
    }

    @Test func typoIsReportedAsTypo() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        // A typo, then the key in lower case with spaces (the parser ignores both).
        let spaced = rig.recoveryText.lowercased().replacingOccurrences(of: "-", with: " ")
        let report = try await rig.run(
            commitArgs + ["--invite", invite], answers: ["NOT-A-KEY-12345", spaced])
        #expect(rig.prompts.count == 2)
        #expect(rig.lines.filter { $0 == "That is not a recovery key: check for a typo." }.count == 1)
        #expect(!rig.lines.contains { $0.contains("NOT-A-KEY") })
        #expect(outcomes(report)[e1] == .created)
    }

    // MARK: Uploads

    @Test func uploadKeyFromKeychainItem() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try rig.secrets.write("upload-key-1", service: "immich-upload", account: "me")
        let library = FakeLibrary()
        rig.immichHandler = { library.handle($0) }

        let report = try await rig.run(
            commitArgs + ["--invite", invite, "--upload-unmatched", "--upload-key-item", "immich-upload"],
            answers: [rig.recoveryText])
        #expect(rig.immichKeys == ["upload-key-1"])
        #expect(rig.prompts == ["Recovery key: "])
        #expect(report.count(.uploaded) == 1)
        #expect(library.count == 1)
        #expect(try ImportState.load(out: rig.f.out)?.immichUploads.count == 1)
    }

    @Test func keychainUploadKeyIsReadBeforePairing() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        await #expect(throws: ImportRunError.uploadKeyMissing) {
            try await rig.run(
                commitArgs + ["--invite", invite, "--upload-unmatched", "--upload-key-item", "missing-item"],
                answers: [rig.recoveryText])
        }
        // Nothing contacted, nothing paired: the invite is not spent.
        #expect(rig.connections.isEmpty)
        #expect(await rig.server.pairings.isEmpty)
        #expect(rig.prompts.isEmpty)
        #expect(rig.secrets.count == 0)
    }

    @Test func retryHiddenDuplicatesUploadsAPurgedOne() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        let library = FakeLibrary()
        rig.immichHandler = { library.handle($0) }
        try rig.secrets.write("upload-key-1", service: "immich-upload", account: "me")
        let p4 = AssetRef(entryFile: e2, assetId: "P4").key
        // An earlier run recorded P4 as hidden in the Locked Folder; the user has since purged it.
        let purged = "9a9a9a9a-0000-4000-8000-000000000000"
        try ImportState(server: serverURL, hiddenDuplicates: [p4: purged]).save(out: rig.f.out)
        let uploads = commitArgs + ["--invite", invite, "--upload-unmatched", "--upload-key-item", "immich-upload"]

        // Without the flag: a lookup only, never an upload.
        let first = try await rig.run(uploads, answers: [rig.recoveryText])
        #expect(first.count(.duplicateInTrash) == 1)
        #expect(library.count == 0)
        #expect(try ImportState.load(out: rig.f.out)?.hiddenDuplicates == [p4: purged])

        // With it: looked up as a duplicate in the trash, gone, so uploaded again and linked.
        let retried = try await rig.run(uploads + ["--retry-hidden-duplicates"], answers: [rig.recoveryText])
        #expect(retried.count(.uploaded) == 1)
        #expect(retried.count(.duplicateInTrash) == 0)
        #expect(outcomes(retried)[e2] == .updated)
        #expect(library.count == 1)
        let state = try #require(try ImportState.load(out: rig.f.out))
        #expect(state.hiddenDuplicates.isEmpty)
        #expect(state.trashedDuplicates.isEmpty)
        #expect(state.immichUploads[p4] != nil)
    }

    @Test func uploadKeyFromPromptOrMissing() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        let library = FakeLibrary()
        rig.immichHandler = { library.handle($0) }

        // No item and an empty answer; an item that is not there: nothing is sent.
        await #expect(throws: ImportRunError.uploadKeyMissing) {
            try await rig.run(
                commitArgs + ["--invite", invite, "--upload-unmatched"], answers: [rig.recoveryText, " "])
        }
        await #expect(throws: ImportRunError.uploadKeyMissing) {
            try await rig.run(
                commitArgs + ["--upload-unmatched", "--upload-key-item", "missing-item"], answers: [rig.recoveryText])
        }
        #expect(await rig.server.count(.putEntry) == 0)
        #expect(rig.immichKeys.isEmpty)

        let report = try await rig.run(
            commitArgs + ["--upload-unmatched"], answers: [rig.recoveryText, " upload-key-2\n"])
        #expect(rig.immichKeys == ["upload-key-2"])
        #expect(rig.prompts.suffix(2) == ["Recovery key: ", "Immich API key with asset.upload and asset.read: "])
        #expect(report.count(.uploaded) == 1)
    }

    @Test func uploadForbiddenNamesBothPermissions() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        rig.immichHandler = { _ in UploadReply(status: 403, body: "{}") }
        do {
            try await rig.run(
                commitArgs + ["--invite", invite, "--upload-unmatched"], answers: [rig.recoveryText, "upload-key"])
            Issue.record("expected an error")
        } catch {
            #expect(error as? ImmichError == .forbidden)
            let message = ImportMessages.message(for: error)
            #expect(message.contains("asset.upload") && message.contains("asset.read"))
        }
    }

    // MARK: Reruns with a changed export

    @Test func exportChangeIsRefusedOnARerun() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        let puts = await rig.server.count(.putEntry)
        let connections = rig.connections.count
        // The map sidecar is gone (an incomplete export): entry 1 would silently lose its places.
        try FileManager.default.removeItem(at: rig.f.exportFolder.appendingPathComponent("Resources/M1.json"))

        // The commit refuses before any call; the dry run shows the same refusal.
        for (arguments, mode) in [(commitArgs, ImportReport.Mode.commit), (["--allow-undecided"], .dryRun)] {
            await #expect(throws: ImportRunError.refused(problems: 1)) {
                try await rig.run(arguments, answers: [rig.recoveryText])
            }
            let report = try rig.savedReport()
            #expect(report.mode == mode)
            #expect(report.problems == [PlanProblem(kind: .contentChanged, entryFile: e1)])
            #expect(report.entries.isEmpty)
        }
        #expect(rig.lines.contains("  contentChanged: 1"))
        #expect(rig.lines.contains { $0.contains("To store the change anyway, add --allow-content-change.") })
        #expect(rig.connections.count == connections)
        #expect(rig.prompts.count == 1)
        #expect(await rig.server.count(.putEntry) == puts)

        // Allowed: the dry run shows the update, the commit stores it, and a plain rerun is quiet.
        let dry = try await rig.run(["--allow-undecided", "--allow-content-change"])
        #expect(outcomes(dry) == [e1: .updated, e2: .unchanged, e3: .unchanged])
        let stored = try await rig.run(commitArgs + ["--allow-content-change"], answers: [rig.recoveryText])
        #expect(outcomes(stored) == [e1: .updated, e2: .unchanged, e3: .unchanged])
        let plain = try await rig.run(["--allow-undecided"])
        #expect(plain.count(.updated) == 0)
        let start = try #require(rig.lines.lastIndex(of: "Dry run: nothing was sent. A commit run would do this:"))
        #expect(rig.lines[start...].contains("  updated: 0"))
    }

    @Test func finderFilesDoNotRefuseARerun() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        // Finder adds .DS_Store; a stray note is a nonHTMLFile issue: neither is an export change.
        let entries = rig.f.exportFolder.appendingPathComponent("Entries")
        for name in [".DS_Store", "notes.txt"] {
            try Data("x".utf8).write(to: entries.appendingPathComponent(name))
        }
        let dry = try await rig.run(["--allow-undecided"])
        #expect(dry.problems.isEmpty)
        #expect(dry.count(.updated) == 0)
        let rerun = try await rig.run(commitArgs, answers: [rig.recoveryText])
        #expect(outcomes(rerun) == [e1: .unchanged, e2: .unchanged, e3: .unchanged])
    }

    @Test func choiceChangesAreNotRefused() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])

        // Another decision and another time zone: the entries change, as asked. The second write
        // of the run fails, so the rerun finds records of both inputs.
        try rig.decide([review("P2", "im-p2b"), review("P3", "im-p3")])
        let zone = ["--time-zone", "Europe/Lisbon"]
        await rig.server.fail(.putEntry, call: 5, with: URLError(.networkConnectionLost))
        await #expect(throws: URLError.self) { try await rig.run(commitArgs + zone, answers: [rig.recoveryText]) }

        let dry = try await rig.run(["--allow-undecided"] + zone)
        #expect(outcomes(dry) == [e1: .unchanged, e2: .updated, e3: .updated])
        let rerun = try await rig.run(commitArgs + zone, answers: [rig.recoveryText])
        #expect(outcomes(rerun) == [e1: .unchanged, e2: .updated, e3: .updated])
        #expect(try rig.savedReport().problems.isEmpty)
    }

    @Test func uploadThenFailedWriteIsNotRefused() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        let library = FakeLibrary()
        rig.immichHandler = { library.handle($0) }
        try rig.secrets.write("upload-key-1", service: "immich-upload", account: "me")
        try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        // The upload of P4 is recorded, then the write of its entry fails.
        let puts = await rig.server.count(.putEntry)
        await rig.server.fail(.putEntry, call: puts + 1, with: URLError(.networkConnectionLost))
        let uploads = commitArgs + ["--upload-unmatched", "--upload-key-item", "immich-upload"]
        await #expect(throws: URLError.self) { try await rig.run(uploads, answers: [rig.recoveryText]) }
        #expect(try ImportState.load(out: rig.f.out)?.immichUploads.count == 1)

        // The new link is not an export change: the rerun stores it, with no new upload.
        let dry = try await rig.run(["--allow-undecided"])
        #expect(outcomes(dry)[e2] == .updated)
        let rerun = try await rig.run(commitArgs, answers: [rig.recoveryText])
        #expect(outcomes(rerun)[e2] == .updated)
        #expect(library.count == 1)
    }

    @Test func moreParseIssuesAreRefused() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        let before = try #require(try ImportState.load(out: rig.f.out)?.inputs).exportIssues["missingMediaFile"] ?? 0
        // A media file is gone (P4, not in Immich: no entry changes, only the issue count grows).
        try FileManager.default.removeItem(at: rig.f.exportFolder.appendingPathComponent("Resources/P4.jpeg"))

        for arguments in [commitArgs, ["--allow-undecided"]] {
            await #expect(throws: ImportRunError.refused(problems: 1)) {
                try await rig.run(arguments, answers: [rig.recoveryText])
            }
            #expect(try rig.savedReport().problems.map(\.kind) == [.exportIssuesGrew])
        }
        let allowed = try await rig.run(commitArgs + ["--allow-content-change"], answers: [rig.recoveryText])
        #expect(outcomes(allowed) == [e1: .unchanged, e2: .unchanged, e3: .unchanged])
        #expect(try ImportState.load(out: rig.f.out)?.inputs?.exportIssues["missingMediaFile"] == before + 1)
        // The new counts are recorded: a plain rerun goes on.
        let plain = try await rig.run(commitArgs, answers: [rig.recoveryText])
        #expect(outcomes(plain) == [e1: .unchanged, e2: .unchanged, e3: .unchanged])
    }

    // MARK: The out folder lock

    @Test func secondRunOnTheSameOutFolderIsRefused() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try await rig.run(["--allow-undecided"])
        let lockFile = rig.f.out.appendingPathComponent("import.lock")
        #expect(permissions(lockFile) == 0o600)
        try FileManager.default.removeItem(at: ImportReport.file(out: rig.f.out))

        // Another run holds the lock.
        let fd = open(lockFile.path, O_RDWR)
        #expect(fd >= 0)
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        for arguments in [["--allow-undecided"], commitArgs + ["--invite", invite]] {
            await #expect(throws: ImportRunError.busy) { try await rig.run(arguments, answers: [rig.recoveryText]) }
        }
        #expect(rig.connections.isEmpty)
        #expect(rig.prompts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: ImportReport.file(out: rig.f.out).path))
        #expect(
            ImportMessages.message(ImportRunError.busy)
                == "Another import run uses this out folder. Nothing was sent. Wait until it ends, then run again.")

        // Released: runs go on again, one after the other.
        flock(fd, LOCK_UN)
        close(fd)
        try await rig.run(["--allow-undecided"])
        try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
    }

    @Test func changedInAppNoteNamesALostState() {
        let report = ImportReport(mode: .commit, counts: ["entries": 2, "changedInApp": 2])
        #expect(
            report.summary.contains(
                "  changedInApp: 2 (edited in the app: the app's version stays; it may also mean the state file was lost, see README)"
            ))
    }

    // MARK: Restores and messages

    @Test func restoredServerNeedsTheFlag() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        try await rig.run(commitArgs + ["--invite", invite], answers: [rig.recoveryText])
        await rig.server.restore(await rig.server.entries, feedId: String(repeating: "b", count: 32))

        do {
            try await rig.run(commitArgs, answers: [rig.recoveryText])
            Issue.record("expected serverRestored")
        } catch {
            #expect(error as? ImporterError == .serverRestored)
            let message = ImportMessages.message(for: error)
            #expect(message.contains("--accept-restored-server"))
            #expect(message.contains("Only after every app has synced"))
        }
        let accepted = try await rig.run(commitArgs + ["--accept-restored-server"], answers: [rig.recoveryText])
        #expect(outcomes(accepted) == [e1: .unchanged, e2: .unchanged, e3: .unchanged])
    }

    @Test func errorMessagesAreFixed() {
        let entryId = "6a1f9b2c-0d3e-4f5a-8b6c-7d8e9f0a1b2c"
        let failing = URL(string: "https://secret-host.example/v1/entries/\(entryId)")!
        let urlError = URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: failing])
        let errors: [any Error] = [
            urlError, POSIXError(.ENOENT),
            CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: "/x/Title.html"]),
            OpenJournalAPIError.http(502), OpenJournalAPIError.feedChanged, ImmichError.forbidden,
            ImmichError.unauthorized, ImporterError.serverRestored, ImporterError.idsFromAnotherKey,
            ImporterError.duplicateEntryIds, EntryBuildError.bodyUnreadable,
            ImportFileError.cannotWrite("import-state.json"),
            HiddenPromptError.noTerminal, SecretStoreError.keychain(-128),
        ]
        for error in errors {
            let message = ImportMessages.message(for: error)
            #expect(!message.isEmpty)
            #expect(!message.contains("secret-host"))
            #expect(!message.contains(entryId))
            #expect(!message.contains("Title"))
        }
        #expect(ImportMessages.message(for: urlError).contains("URLError -1001"))
        #expect(
            ImportMessages.message(for: HiddenPromptError.noTerminal)
                == "Run the import in Terminal: the recovery key is typed at a hidden prompt.")
        for error in [
            ImportRunError.refused(problems: 2), .noKeyring, .needsInvite, .deviceRevoked, .recoveryKeyRejected,
            .uploadKeyMissing, .serverMismatch, .inviteRejected, .noMatches, .noExport,
            .damagedFile("import-state.json"), .immichKeyRefused, .immichUnreachable, .immichAddressRefused, .busy,
        ] {
            #expect(!ImportMessages.message(error).isEmpty)
        }
        #expect(ImportMessages.message(ImportRunError.damagedFile("run.json")).hasPrefix("run.json"))
    }

    // MARK: The console

    @Test func consoleHasNoPrivateText() async throws {
        let rig = try RunnerRig()
        defer { rig.remove() }
        let library = FakeLibrary()
        rig.immichHandler = { library.handle($0) }
        try rig.secrets.write("upload-key-secret", service: "immich-upload", account: "me")

        var stale = rig.f.decisions
        stale.matches = String(repeating: "0", count: 64)
        try DecisionStore.save(stale, out: rig.f.out)
        await #expect(throws: ImportRunError.refused(problems: 1)) { try await rig.run(["--allow-undecided"]) }
        try DecisionStore.save(rig.f.decisions, out: rig.f.out)

        try await rig.run(["--allow-undecided", "--upload-unmatched"], environment: ["IMMICH_API_KEY": "read-secret"])
        let arguments =
            commitArgs + [
                "--invite", "SECR-ET12", "--upload-unmatched", "--upload-key-item", "immich-upload",
            ]
        try await rig.run(arguments, answers: ["TYPO-KEY", rig.recoveryText])
        try await rig.run(arguments, answers: [rig.recoveryText])
        let uploaded = try #require(try ImportState.load(out: rig.f.out)?.immichUploads.values.first)

        let forbidden = [
            "River", "walk", "Notes", "Quarta", "Sun", "Tea", "chips", "Fish", "Entries/", ".html", "Resources/",
            "P1", "P4", "im-p1", "im-l1", "im-v1", "im-p2b", "im-p3", uploaded, "journal.test", "immich.test",
            "fake-token", "upload-key-secret", "read-secret", "SECR-ET12", "TYPO-KEY", rig.recoveryText,
            rig.f.out.path, rig.f.exportFolder.path,
        ]
        #expect(rig.lines.count > 10)
        for line in rig.lines {
            for word in forbidden {
                #expect(!line.contains(word), "a console line holds private text")
            }
        }
    }
}
