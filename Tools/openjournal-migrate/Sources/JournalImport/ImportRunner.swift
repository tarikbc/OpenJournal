import AppleJournalExport
import Darwin
import Foundation
import MediaMatcher
import OpenJournalCore

/// What the runner uses outside the process. `live(session:)` is the real set; tests pass fakes.
public struct ImportDependencies: Sendable {
    /// The Keychain (the device token; the upload key item).
    public var secrets: any SecretStore
    /// An OpenJournal client for the server, with the device token (nil to pair).
    public var connect: @Sendable (_ server: URL, _ token: String?) -> any ImportServer
    /// An Immich client: the read key (lookups) or the upload key (uploads).
    public var immich: @Sendable (_ address: URL, _ key: String) -> ImmichClient
    /// A hidden prompt (the recovery key; the upload key without a Keychain item).
    public var readSecret: @Sendable (_ prompt: String) throws -> String
    /// One console line: counts and fixed text only.
    public var say: @Sendable (String) -> Void
    /// Checks the picks from "Show more from Immich" instead of an Immich client (tests).
    public var lookupOverride: (any AssetLookup)?

    public init(
        secrets: any SecretStore, connect: @escaping @Sendable (_ server: URL, _ token: String?) -> any ImportServer,
        immich: @escaping @Sendable (_ address: URL, _ key: String) -> ImmichClient,
        readSecret: @escaping @Sendable (_ prompt: String) throws -> String, say: @escaping @Sendable (String) -> Void,
        lookupOverride: (any AssetLookup)? = nil
    ) {
        self.secrets = secrets
        self.connect = connect
        self.immich = immich
        self.readSecret = readSecret
        self.say = say
        self.lookupOverride = lookupOverride
    }

    /// The Keychain, clients over `session`, the hidden terminal prompt, and standard output.
    public static func live(session: URLSession) -> ImportDependencies {
        ImportDependencies(
            secrets: KeychainSecretStore(),
            connect: { server, token in OpenJournalClient(baseURL: server, token: token, session: session) },
            immich: { address, key in ImmichClient(baseURL: address, apiKey: key, session: session) },
            readSecret: { prompt in try HiddenPrompt.read(prompt) },
            say: { line in FileHandle.standardOutput.write(Data((line + "\n").utf8)) })
    }
}

/// Why an import run stops before or around the commit. The cases hold no path, title, id or key
/// (`damagedFile` holds only a file name of the out folder). `ImportMessages` gives the console
/// line of each.
public enum ImportRunError: Error, Equatable, Sendable {
    /// The plan cannot run: the report lists why (nothing was sent).
    case refused(problems: Int)
    /// The server has no keyring: the journal is not set up in the app yet.
    case noKeyring
    /// No device token for this server in the Keychain, and no `--invite`.
    case needsInvite
    /// The server refused the device token: it was revoked. The token is deleted from the Keychain.
    case deviceRevoked
    /// Three recovery keys did not open the keyring.
    case recoveryKeyRejected
    /// `--upload-unmatched` without an upload key.
    case uploadKeyMissing
    /// The out folder's import state belongs to another OpenJournal server.
    case serverMismatch
    /// The server refused the invite (wrong, used, expired), or pairing is locked for a while.
    case inviteRejected
    /// No `matches.json` in the out folder.
    case noMatches
    /// No export folder to read (none given, none in `run.json`, or no `Entries` in it).
    case noExport
    /// A file of the out folder cannot be read or decoded (its name only).
    case damagedFile(String)
    /// Immich refused `IMMICH_API_KEY` during the check of the search picks.
    case immichKeyRefused
    /// Immich could not be asked about the search picks (network, server error).
    case immichUnreachable
    /// The Immich address of `run.json` is not https (or http to this Mac): no key is sent to it.
    case immichAddressRefused
    /// Another import run holds the lock of the out folder (`import.lock`).
    case busy
}

/// An import run: load the out folder, plan, then a dry run or a commit run.
///
/// Order: (1) the out folder's files and the export, the out folder set to 700, then the lock of
/// the out folder (`import.lock`: one run at a time); (2) the plan without the Immich lookup, so
/// that a refusal list is always shown (a lookup or network error can never hide it); (3) only
/// then, when there are picks from "Show more from Immich", the plan with the lookup (a commit
/// requires it). (4) Unless `--allow-content-change`, the check of `ImportInputs.changes` against
/// the state: a rerun whose export changed is refused like a plan with problems. A plan that
/// cannot run saves its report and throws `refused` before any OpenJournal call. (5) A dry run
/// makes no OpenJournal call and saves its report. (6) A commit checks the state's server and
/// reads a Keychain upload key, pairs once (device "Mac import", the token kept in the Keychain),
/// unlocks the journal with the recovery key typed at a hidden prompt, and stores the plan with
/// `Importer`.
public struct ImportRunner: Sendable {
    /// The Keychain service of the device token (the account is the server key).
    public static let deviceService = "OpenJournal import device"
    /// The device name the import pairs as.
    public static let deviceName = "Mac import"
    // The last two console lines of a commit run: first whether the export may be deleted, then
    // the device and the token. They are revoked and deleted only with the export: a rerun that
    // is still needed then needs no new invite and makes no new "Mac import" device.

    /// The next to last line when nothing is stored only in the export.
    public static let deleteExport =
        "Every item is stored on the server or in Immich. Check the journal in the app, then delete the export folder and the out folder."
    /// The last line after `deleteExport`, with the device token in the Keychain.
    public static let revokeAndDeleteToken =
        "Then revoke every \"Mac import\" device on the server (openjournal devices, then openjournal revoke <id> for each) and delete the device token: security delete-generic-password -s \"\(deviceService)\""
    /// The last line after `deleteExport`, without a device token in the Keychain.
    public static let revokeDevices =
        "Then revoke every \"Mac import\" device on the server (openjournal devices, then openjournal revoke <id> for each)."
    /// The next to last line when `count` items are stored only in the export.
    public static func keepExport(_ count: Int) -> String {
        "Keep the export folder: \(count) items are stored nowhere else (see import-report.json)"
    }
    /// The last line after `keepExport`, with the device token in the Keychain.
    public static let keepDevice =
        "Check the journal in the app. Keep the device and the token for the next run: revoke every \"Mac import\" device and delete the token only when a run says the export can be deleted."
    /// The last line after `keepExport`, without a device token in the Keychain.
    public static let keepDeviceWithoutToken =
        "Check the journal in the app. Revoke every \"Mac import\" device only when a run says the export can be deleted."
    /// The console line after a commit when the device token is in the Keychain.
    public static let tokenStays = "The device token stays in the Keychain (\(deviceService)) for a rerun."
    public static let recoveryPrompt = "Recovery key: "
    public static let uploadKeyPrompt = "Immich API key with asset.upload and asset.read: "
    static let typo = "That is not a recovery key: check for a typo."
    static let wrongKey = "This recovery key does not open the journal on this server."
    static let recoveryTries = 3

    private let options: ImportOptions
    private let dependencies: ImportDependencies

    public init(options: ImportOptions, dependencies: ImportDependencies) {
        self.options = options
        self.dependencies = dependencies
    }

    private func say(_ line: String) { dependencies.say(line) }

    public func run() async throws -> ImportReport {
        let inputs = try loadInputs()
        let lock = try OutFolderLock(out: options.out)
        defer { lock.release() }
        var plan = try await makePlan(inputs)
        let state = try loadState()
        if !options.allowContentChange {
            // A throwaway key: the content hash does not use the ids.
            let changes = try inputs.fingerprint.changes(
                plan, builder: makeBuilder(inputs, key: JournalKey.generate()), state: state)
            if !changes.isEmpty {
                plan.problems += changes
                try refuse(plan)
            }
        }
        guard options.commit else { return try dryRun(plan, inputs: inputs, state: state) }
        return try await commit(plan, inputs: inputs, state: state)
    }

    private func makeBuilder(_ inputs: Inputs, key: JournalKey) -> EntryBuilder {
        EntryBuilder(exportRoot: inputs.export.root, timeZone: options.timeZone, ids: ImportIDs(key: key))
    }

    // MARK: (1) Inputs

    struct Inputs {
        var export: ExportParseResult
        var matches: MatchFile
        var matchesSHA: String
        var decisions: DecisionsFile?
        /// What the state records of this run (`ImportInputs`).
        var fingerprint: ImportInputs
        /// The Immich address a key may go to (`--immich`, else `run.json`'s under the address
        /// rule), or nil.
        var immich: URL?
    }

    private func loadInputs() throws -> Inputs {
        let fm = FileManager.default
        let out = options.out
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: out.path, isDirectory: &isFolder), isFolder.boolValue,
            fm.fileExists(atPath: MatchStore.file(out: out).path)
        else { throw ImportRunError.noMatches }
        do {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: out.path)
        } catch {
            throw UsageError("Cannot set permissions 700 on the out folder.")
        }
        if MatchOptions.looksSynced(out) {
            say("Warning: the out folder looks synced. It holds the titles of your entries; use a local folder.")
        }

        // One read: the SHA and the decoded file come from the same bytes.
        guard let data = try? Data(contentsOf: MatchStore.file(out: out)) else {
            throw ImportRunError.damagedFile("matches.json")
        }
        let matches: MatchFile
        do {
            matches = try JSONDecoder().decode(MatchFile.self, from: data)
        } catch {
            let first = data.first { !Set<UInt8>([0x20, 0x09, 0x0A, 0x0D]).contains($0) }
            if first == UInt8(ascii: "[") {
                throw UsageError("matches.json was made by an older version of the tool. Run match again first.")
            }
            throw ImportRunError.damagedFile("matches.json")
        }
        let sha = ImportInputs.sha256(data)

        // Decoded as it is: `DecisionStore.load` would write a backup.
        var decisions: DecisionsFile?
        var decisionsSHA: String?
        let decisionsURL = DecisionStore.file(out: out)
        if fm.fileExists(atPath: decisionsURL.path) {
            guard let bytes = try? Data(contentsOf: decisionsURL),
                let decoded = try? JSONDecoder().decode(DecisionsFile.self, from: bytes)
            else { throw ImportRunError.damagedFile("decisions.json") }
            decisions = decoded
            decisionsSHA = ImportInputs.sha256(bytes)
        }

        let recordedServer: URL?
        let recordedExport: URL?
        do {
            recordedServer = try MatchOptions.recordedServer(out: out)
            recordedExport = try MatchOptions.recordedExport(out: out)
        } catch {
            throw ImportRunError.damagedFile("run.json")
        }
        guard let exportFolder = options.export ?? recordedExport else { throw ImportRunError.noExport }
        let export: ExportParseResult
        do {
            export = try ExportParser.parse(folder: exportFolder)
        } catch {
            throw ImportRunError.noExport
        }

        // A key goes only to the server of the match run, under the address rule of match.
        var immich: URL?
        if let given = options.immich {
            if let recordedServer, MatchOptions.serverKey(given) != MatchOptions.serverKey(recordedServer) {
                throw UsageError(
                    "This out folder was made with another Immich server. Give the address you gave to match, or leave out --immich."
                )
            }
            immich = given
        } else if let recordedServer {
            immich = MatchOptions.immichAddress(recordedServer.absoluteString)
        }
        let fingerprint = ImportInputs(
            matchesSHA: sha, decisionsSHA: decisionsSHA, timeZone: options.timeZone, issues: export.issues)
        return Inputs(
            export: export, matches: matches, matchesSHA: sha, decisions: decisions, fingerprint: fingerprint,
            immich: immich)
    }

    private func loadState() throws -> ImportState? {
        do {
            return try ImportState.load(out: options.out)
        } catch ImportFileError.damaged(let name) {
            throw ImportRunError.damagedFile(name)
        }
    }

    // MARK: (2, 3) Plan

    private func makePlan(_ inputs: Inputs) async throws -> ImportPlan {
        func plan(lookup: (any AssetLookup)?, requireLookup: Bool) async throws -> ImportPlan {
            try await ImportPlanner.plan(
                export: inputs.export, matches: inputs.matches, matchesSHA: inputs.matchesSHA,
                decisions: inputs.decisions, allowUndecided: options.allowUndecided, lookup: lookup,
                requireLookup: requireLookup)
        }
        // Without the lookup first: it makes no call, so nothing can hide the refusal list.
        let base = try await plan(lookup: nil, requireLookup: false)
        guard base.isRunnable else { try refuse(base) }
        // No pick from "Show more from Immich": the lookup would change nothing.
        guard base.searchPicksUnchecked > 0 else { return base }

        let lookup: (any AssetLookup)? =
            dependencies.lookupOverride
            ?? inputs.immich.flatMap { address in options.immichReadKey.map { dependencies.immich(address, $0) } }
        guard lookup != nil || options.commit else {
            say("Set IMMICH_API_KEY (a key with asset.read) to check the picks from \"Show more from Immich\".")
            return base
        }
        let checked: ImportPlan
        do {
            checked = try await plan(lookup: lookup, requireLookup: options.commit)
        } catch {
            let refused = [ImmichError.unauthorized, .forbidden].contains(error as? ImmichError)
            guard options.commit else {
                say(
                    refused
                        ? "Immich refused IMMICH_API_KEY: the picks from \"Show more from Immich\" are not checked."
                        : "Immich did not answer: the picks from \"Show more from Immich\" are not checked.")
                return base
            }
            throw refused ? ImportRunError.immichKeyRefused : ImportRunError.immichUnreachable
        }
        guard checked.isRunnable else { try refuse(checked) }
        return checked
    }

    /// Saves the report of a plan that cannot run, says why, and throws `refused`.
    private func refuse(_ plan: ImportPlan) throws -> Never {
        let report = ImportReport.refused(plan, mode: options.commit ? .commit : .dryRun)
        try report.save(out: options.out)
        for line in report.summary { say(line) }
        for line in Self.hints(plan.problems) { say(line) }
        throw ImportRunError.refused(problems: plan.problems.count)
    }

    /// What to do about each kind of problem: fixed lines, one per group, in a fixed order.
    static func hints(_ problems: [PlanProblem]) -> [String] {
        let kinds = Set(problems.map(\.kind))
        var lines: [String] = []
        func hint(_ group: Set<PlanProblem.Kind>, _ line: String) {
            if !kinds.isDisjoint(with: group) { lines.append(line) }
        }
        hint(
            [.matcherTooOld, .matchesRetry],
            "Run match again: matches.json is from an older version, or some items must be matched again.")
        hint(
            [.assetWithoutResult, .resultWithoutAsset],
            "The export is not the one that was matched, or match ran with --limit: run match on the whole export.")
        hint(
            [.decisionsForOtherMatches],
            "decisions.json was made for another matches.json: open review once, so it carries the choices over.")
        hint(
            [
                .decisionWithoutResult, .decisionStatusMismatch, .decisionAssetNotCandidate, .dayDecisionUnknownEntry,
                .dayDecisionWrongFrom, .dayDecisionBadDay,
            ], "Some choices in decisions.json do not fit matches.json: check them in review.")
        hint(
            [.searchPickNotFound, .searchPickWrongType],
            "Some picks from \"Show more from Immich\" are not in Immich, are in its trash, or have another type: choose them again in review."
        )
        hint(
            [.searchPickUnchecked],
            "Set IMMICH_API_KEY (a key with asset.read): a commit checks each pick from \"Show more from Immich\".")
        hint(
            [.undecided],
            "Decide the open items in review, or add --allow-undecided to import them without a link.")
        hint(
            [.contentChanged, .exportIssuesGrew],
            "The export gives other entries than at their last import with the same matches.json, decisions.json and time zone, or it has more parse issues: give the complete export of the last run (--export). To store the change anyway, add --allow-content-change."
        )
        return lines
    }

    // MARK: (4) Dry run

    private func dryRun(_ plan: ImportPlan, inputs: Inputs, state: ImportState?) throws -> ImportReport {
        // A throwaway key: the dry run seals only to check sizes, and the hash does not use the ids.
        let builder = makeBuilder(inputs, key: JournalKey.generate())
        let report = try DryRunner.run(plan, builder: builder, state: state, uploadUnmatched: options.uploadUnmatched)
        try report.save(out: options.out)
        for line in report.summary { say(line) }
        say("To store the entries, run the same command with --commit --server <url> (see README).")
        return report
    }

    // MARK: (5) Commit

    private func commit(_ plan: ImportPlan, inputs: Inputs, state loaded: ImportState?) async throws
        -> ImportReport
    {
        guard let server = options.server else { throw UsageError(ImportOptions.usage) }
        let serverKey = MatchOptions.serverKey(server)
        // Bodies of uploads that a killed run left in the temp folder.
        ImmichClient.removeStaleUploadBodies()
        // Before any call, so these refusals never spend an invite. (A refusal after pairing keeps
        // the device token in the Keychain: the rerun needs no new invite.)
        var state = loaded ?? ImportState(server: serverKey)
        guard state.server == serverKey else { throw ImportRunError.serverMismatch }
        var uploadAddress: URL?
        var itemKey: String?
        if options.uploadUnmatched {
            guard let address = inputs.immich else { throw ImportRunError.immichAddressRefused }
            uploadAddress = address
            // A Keychain upload key is read before pairing: a missing item spends no invite.
            if let item = options.uploadKeyItem { itemKey = try uploadKey(item: item) }
        }
        if options.retryHiddenDuplicates {
            // Looked up again as duplicates in the trash: linked once readable, uploaded again once
            // purged, hidden again when Immich still gives the same id.
            state.trashedDuplicates.merge(state.hiddenDuplicates) { _, hidden in hidden }
            state.hiddenDuplicates = [:]
        }

        let (token, tokenKept) = try await deviceToken(server: server, serverKey: serverKey)
        let client = dependencies.connect(server, token)
        do {
            guard let keyring = try await client.keyring() else { throw ImportRunError.noKeyring }
            let key = try unlock(keyring)
            var uploader: (any MediaUploading)?
            if let uploadAddress {
                let uploadKey = try itemKey ?? promptedUploadKey()
                uploader = ImmichMediaUploader(client: dependencies.immich(uploadAddress, uploadKey))
            }
            let importer = Importer(
                server: client, key: key, builder: makeBuilder(inputs, key: key), uploader: uploader, out: options.out,
                acceptRestoredServer: options.acceptRestoredServer, inputs: inputs.fingerprint,
                progress: dependencies.say)
            let report = try await importer.commit(plan, state: &state)
            try report.save(out: options.out)
            for line in report.summary { say(line) }
            if tokenKept { say(Self.tokenStays) }
            let kept = Self.keptOnlyInExport(report)
            if kept == 0 {
                say(Self.deleteExport)
                say(tokenKept ? Self.revokeAndDeleteToken : Self.revokeDevices)
            } else {
                say(Self.keepExport(kept))
                say(tokenKept ? Self.keepDevice : Self.keepDeviceWithoutToken)
            }
            return report
        } catch OpenJournalAPIError.unauthorized {
            // The device was revoked: a token that no longer works is of no use.
            try? dependencies.secrets.delete(service: Self.deviceService, account: serverKey)
            throw ImportRunError.deviceRevoked
        }
    }

    /// The items of a commit that the export holds and the server and Immich do not: an entry
    /// not stored (`tooLarge`, `conflict`, `cannotOpen`), a photo or video not linked
    /// (`notInImmich`, `duplicateInTrash` (also a hidden duplicate in the Locked Folder),
    /// `undecided`), and an item not carried (`attachmentTooLarge`, `unknownKind`). Zero: the export
    /// may be deleted.
    public static func keptOnlyInExport(_ report: ImportReport) -> Int {
        let reasons: [ReportReason] = [.notInImmich, .duplicateInTrash, .undecided, .attachmentTooLarge, .unknownKind]
        let outcomes: [EntryOutcome] = [.tooLarge, .conflict, .cannotOpen]
        return reasons.map(report.count).reduce(0, +) + outcomes.map(report.count).reduce(0, +)
    }

    /// The stored device token of the server, or a new one from the invite (paired as "Mac
    /// import" and kept in the Keychain). `kept`: the token is in the Keychain for a rerun.
    private func deviceToken(server: URL, serverKey: String) async throws -> (token: String, kept: Bool) {
        if let token = try dependencies.secrets.read(service: Self.deviceService, account: serverKey), !token.isEmpty {
            if options.invite != nil { say("This Mac is already paired with this server: the invite is not used.") }
            return (token, true)
        }
        guard let invite = options.invite else { throw ImportRunError.needsInvite }
        let paired: PairResult
        do {
            paired = try await dependencies.connect(server, nil).pair(code: invite, deviceName: Self.deviceName)
        } catch OpenJournalAPIError.invalidInvite, OpenJournalAPIError.pairingLocked {
            throw ImportRunError.inviteRejected
        }
        var kept = true
        do {
            try dependencies.secrets.write(paired.token, service: Self.deviceService, account: serverKey)
        } catch {
            kept = false
            say("The device token cannot be kept in the Keychain: a later run needs a new invite.")
        }
        // The id comes from the server: it is shown only when it looks like one.
        let id = paired.deviceId
        let safe =
            (1...64).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        if safe {
            say(
                "Paired as the device \"\(Self.deviceName)\" (id \(id)). Revoke it when the import is done: openjournal revoke \(id)"
            )
        } else {
            say("Paired as the device \"\(Self.deviceName)\". Revoke it when the import is done (openjournal devices).")
        }
        return (paired.token, kept)
    }

    /// The journal key, from a recovery key typed at a hidden prompt (at most 3 tries).
    private func unlock(_ keyring: Keyring) throws -> JournalKey {
        for _ in 0..<Self.recoveryTries {
            let text = try dependencies.readSecret(Self.recoveryPrompt)
            let recovery: RecoveryKey
            do {
                recovery = try RecoveryKey(parsing: text)
            } catch {
                say(Self.typo)
                continue
            }
            do {
                return try keyring.unwrap(with: recovery)
            } catch {
                say(Self.wrongKey)
            }
        }
        throw ImportRunError.recoveryKeyRejected
    }

    /// The Immich upload key from the Keychain item (`--upload-key-item`).
    private func uploadKey(item: String) throws -> String {
        try Self.checkedUploadKey(try dependencies.secrets.read(service: item, account: nil))
    }

    /// The Immich upload key typed at a hidden prompt.
    private func promptedUploadKey() throws -> String {
        try Self.checkedUploadKey(try dependencies.readSecret(Self.uploadKeyPrompt))
    }

    private static func checkedUploadKey(_ key: String?) throws -> String {
        let trimmed = (key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ImportRunError.uploadKeyMissing }
        return trimmed
    }
}

/// The lock of an out folder: `flock` on `<out>/import.lock` (created with mode 600, never
/// through a link) for the length of a run, so two runs never write the state or the report at
/// once. `release()` drops it; the system drops it when the process ends, so a killed run leaves
/// no stale lock (the empty file stays).
struct OutFolderLock {
    static let fileName = "import.lock"
    private let fd: Int32

    /// Throws `ImportRunError.busy` when another run holds the lock.
    init(out: URL) throws {
        let path = out.appendingPathComponent(Self.fileName).path
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ImportFileError.cannotWrite(Self.fileName) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            throw busy ? ImportRunError.busy : ImportFileError.cannotWrite(Self.fileName)
        }
        self.fd = fd
    }

    func release() {
        flock(fd, LOCK_UN)
        close(fd)
    }
}

/// The console line for each error an import run can stop with: fixed text, and at most a status
/// number or a file name of the out folder. An error's own description is never used: a
/// `URLError` holds the server's URL, and other errors can hold a path, a title or an id.
public enum ImportMessages {
    static let rerun = "A rerun is safe: run the same command again."

    public static func message(for error: any Error) -> String {
        switch error {
        case let error as ImportRunError: return message(error)
        case let error as UsageError: return error.message
        case let error as ImporterError: return message(error)
        case let error as OpenJournalAPIError: return message(error)
        case let error as ImmichError: return message(error)
        case let error as ImportFileError:
            switch error {
            case .damaged(let name): return message(ImportRunError.damagedFile(name))
            case .cannotWrite(let name): return "Cannot write \(name) in the out folder."
            }
        case is EntryBuildError:
            return "An entry of the export cannot be read. Check that the export folder is complete. \(rerun)"
        case let error as SecretStoreError:
            switch error {
            case .keychain(let status): return "The Keychain refused the request (status \(status))."
            }
        case is HiddenPromptError:
            return "Run the import in Terminal: the recovery key is typed at a hidden prompt."
        case let error as URLError:
            return "The network or the server did not answer (URLError \(error.code.rawValue)). \(rerun)"
        case let error as POSIXError:
            return "A media file of the export cannot be read for the upload (error \(error.code.rawValue)). \(rerun)"
        case is CancellationError:
            return "Stopped. \(rerun)"
        default:
            return "The import stopped with an unexpected error. \(rerun)"
        }
    }

    public static func message(_ error: ImportRunError) -> String {
        switch error {
        case .refused: return "Nothing was sent."
        case .noKeyring: return "Set up the journal in the app first."
        case .needsInvite:
            return
                "This Mac is not paired with the server. Make an invite on the server (openjournal invite), then run again with --invite <code>."
        case .deviceRevoked:
            return
                "The server refused the device token: the device was revoked. The token was deleted from the Keychain. Make a new invite (openjournal invite), then run again with --invite <code>."
        case .recoveryKeyRejected:
            return
                "No recovery key opened the journal. Nothing was sent. Find the recovery key you wrote down, then run again."
        case .uploadKeyMissing:
            return
                "No Immich upload key. Type it at the prompt, or give --upload-key-item <Keychain service>. The key needs asset.upload and asset.read."
        case .serverMismatch:
            return
                "The import state in the out folder is for another OpenJournal server. Give the server of the earlier commit run."
        case .inviteRejected:
            return
                "The server refused the invite: it is wrong, used or expired, or pairing is locked for a while. Make a new invite (openjournal invite), then run again."
        case .noMatches: return "No matches.json in the out folder. Give the --out folder of a match run."
        case .noExport:
            return
                "No export to read. Give --export <folder>: the extracted Apple Journal export (with Entries and Resources)."
        case .damagedFile(let name): return "\(name) in the out folder is damaged or of another version."
        case .immichKeyRefused:
            return
                "Immich refused IMMICH_API_KEY. The key needs asset.read to check the picks from \"Show more from Immich\". Nothing was sent."
        case .immichUnreachable:
            return
                "Immich did not answer, so the picks from \"Show more from Immich\" cannot be checked. Nothing was sent. Run again later."
        case .immichAddressRefused:
            return
                "The Immich address in run.json is not https (or http to this Mac), so no key is sent to it. Nothing was sent."
        case .busy:
            return "Another import run uses this out folder. Nothing was sent. Wait until it ends, then run again."
        }
    }

    static func message(_ error: ImporterError) -> String {
        switch error {
        case .planNotRunnable: return "The import cannot run. Nothing was sent."
        case .attachmentUnreadable:
            return "An audio file of the export cannot be read, or it changed during the run. \(rerun)"
        case .serverRestored:
            return
                "The OpenJournal server was restored or reset since the last import run. Nothing was sent. Open the app on every device and let it sync with the restored server. Only after every app has synced, run again with --accept-restored-server."
        case .idsFromAnotherKey: return "The entry ids do not come from the journal key. Nothing was sent."
        case .duplicateEntryIds:
            return
                "Two entries of the export give the same entry id (one file name in two Unicode forms?). Nothing was sent."
        }
    }

    static func message(_ error: OpenJournalAPIError) -> String {
        switch error {
        case .unauthorized: return message(ImportRunError.deviceRevoked)
        case .invalidInvite, .pairingLocked: return message(ImportRunError.inviteRejected)
        case .feedChanged, .addressChanged:
            return "The OpenJournal server was restored or reset during the run. \(rerun)"
        case .http(let status): return "The OpenJournal server answered HTTP \(status). \(rerun)"
        case .notFound, .exists, .tooLarge, .conflict, .badRequest, .invalidResponse:
            return "The OpenJournal server gave an answer the import does not expect. \(rerun)"
        }
    }

    static func message(_ error: ImmichError) -> String {
        switch error {
        case .forbidden:
            return
                "Immich refused the upload: the upload key needs the asset.upload and asset.read permissions. Fix the key, then run again. \(rerun)"
        case .unauthorized: return "Immich refused the upload key. Check the key, then run again. \(rerun)"
        case .http(let status): return "Immich answered HTTP \(status) to an upload. \(rerun)"
        case .invalidResponse: return "Immich gave an answer to an upload that the import does not expect. \(rerun)"
        }
    }
}
