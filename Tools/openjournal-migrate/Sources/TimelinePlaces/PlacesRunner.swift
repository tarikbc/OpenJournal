import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore

/// What the runner uses outside the process. `live(session:)` is the real set; tests pass fakes.
public struct PlacesDependencies: Sendable {
    /// The Keychain (the device token).
    public var secrets: any SecretStore
    /// An OpenJournal client for the server, with the device token (nil to pair).
    public var connect: @Sendable (_ server: URL, _ token: String?) -> any PlacesServer
    /// A hidden prompt (the recovery key).
    public var readSecret: @Sendable (_ prompt: String) throws -> String
    /// One console line: counts and fixed text only.
    public var say: @Sendable (String) -> Void
    /// Apple's reverse geocoding (commit runs only).
    public var geocoder: any PlaceGeocoding
    public var clock: NamingClock
    /// The lock and the sealed store of a run (`<temp>/openjournal-places`).
    public var workFolder: URL

    public init(
        secrets: any SecretStore, connect: @escaping @Sendable (_ server: URL, _ token: String?) -> any PlacesServer,
        readSecret: @escaping @Sendable (_ prompt: String) throws -> String,
        say: @escaping @Sendable (String) -> Void, geocoder: any PlaceGeocoding, clock: NamingClock, workFolder: URL
    ) {
        self.secrets = secrets
        self.connect = connect
        self.readSecret = readSecret
        self.say = say
        self.geocoder = geocoder
        self.clock = clock
        self.workFolder = workFolder
    }

    /// The Keychain, clients over `session`, the hidden terminal prompt, standard output, Apple's
    /// geocoder, a real clock, and `openjournal-places` in the temporary folder.
    public static func live(session: URLSession) -> PlacesDependencies {
        PlacesDependencies(
            secrets: KeychainSecretStore(),
            connect: { server, token in OpenJournalClient(baseURL: server, token: token, session: session) },
            readSecret: { prompt in try HiddenPrompt.read(prompt) },
            say: { line in FileHandle.standardOutput.write(Data((line + "\n").utf8)) },
            geocoder: AppleGeocoder(), clock: .live(),
            workFolder: FileManager.default.temporaryDirectory
                .appendingPathComponent("openjournal-places", isDirectory: true))
    }
}

/// Why a places run stops. The cases hold no path, title, id or key. `PlacesMessages` gives the
/// console line of each.
public enum PlacesRunError: Error, Equatable, Sendable {
    /// No device token for this server in the Keychain, and no `--invite`.
    case needsInvite
    /// The server refused the invite (wrong, used, expired), or pairing is locked for a while.
    case inviteRejected
    /// The server refused the device token: it was revoked. The token is deleted from the Keychain.
    case deviceRevoked
    /// The server has no keyring: the journal is not set up in the app yet.
    case noKeyring
    /// Three recovery keys did not open the keyring.
    case recoveryKeyRejected
    /// Another places run holds the lock of the work folder.
    case busy
    /// The work folder cannot be made or used.
    case workFolder
    /// The push stopped; the count of entries it did not send.
    case notAllSent(Int)
}

/// The counts of a run. `naming` and `edits` are nil in a dry run and when no entry changes.
public struct PlacesSummary: Sendable {
    public var timeline: TimelineCounts
    public var plan: PlanCounts
    public var naming: NamingCounts?
    public var edits: EditCounts?

    public init(timeline: TimelineCounts, plan: PlanCounts, naming: NamingCounts? = nil, edits: EditCounts? = nil) {
        self.timeline = timeline
        self.plan = plan
        self.naming = naming
        self.edits = edits
    }
}

/// The work folder of a run (Decision 13): `places.lock`, Core's sealed store, nothing else. The
/// folder is made with mode 700 (an existing one is set to 700; a file or a link is refused); the
/// lock is a `RunLock` on `places.lock`, so one run at a time uses it. A `store` left by a killed
/// run is removed once the lock is held.
struct PlacesWorkFolder {
    static let lockName = "places.lock"
    let folder: URL
    private let lock: RunLock

    /// Throws `PlacesRunError.busy` when another run holds the lock, `.workFolder` otherwise.
    init(_ folder: URL) throws {
        self.folder = folder
        let fm = FileManager.default
        do {
            if let type = try? fm.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType {
                // A link could lead the store anywhere.
                guard type == .typeDirectory else { throw PlacesRunError.workFolder }
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            } else {
                try fm.createDirectory(
                    at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
        } catch {
            throw PlacesRunError.workFolder
        }
        do {
            lock = try RunLock(file: folder.appendingPathComponent(Self.lockName))
        } catch RunLockError.busy {
            throw PlacesRunError.busy
        } catch {
            throw PlacesRunError.workFolder
        }
        if fm.fileExists(atPath: store.path) {
            do {
                try fm.removeItem(at: store)
            } catch {
                lock.release()
                throw PlacesRunError.workFolder
            }
        }
    }

    /// Core's sealed store of this run.
    var store: URL { folder.appendingPathComponent("store", isDirectory: true) }

    /// Removes the store, then drops the lock.
    func release() {
        try? FileManager.default.removeItem(at: store)
        lock.release()
    }
}

/// A places run (design §5.3): adds the places of Google Maps Timeline visits to the journal
/// entries that have none.
///
/// Order, each step before the next: (1) the Timeline files (their errors come before any other
/// step, so they spend no invite); (2) the work folder and its lock, released on every way out;
/// (3) the device token (from the Keychain, or pairing as "Mac places" with the invite); (4) the
/// keyring and the recovery key at a hidden prompt; (5) Core's pull into a fresh sealed store (a
/// dry run through `ReadOnlyJournalAPI`); (6) the plan and its counts; (7) a dry run ends here; (8)
/// a commit names the places (Apple only here) and writes them through Core's sync; (9) the last
/// line: the cleanup (only when nothing is left and the server was not restored), how many
/// entries did not get their places, or that the device stays for the rerun.
@MainActor
public struct PlacesRunner {
    /// The Keychain service of the device token (the account is the server key).
    nonisolated public static let deviceService = "OpenJournal places device"
    nonisolated public static let deviceName = "Mac places"
    nonisolated public static let recoveryPrompt = RecoveryKeyPrompt.prompt
    nonisolated public static let dryRunDone =
        "Dry run: nothing was changed and nothing was sent to Apple. To add the places, run the same command with --commit."
    nonisolated public static let tokenStays =
        "The device token stays in the Keychain (\(deviceService)) for the commit run. If you do not run it, revoke the device \"\(deviceName)\" on the server (openjournal devices, then openjournal revoke <id>) and delete the device token: security delete-generic-password -s \"\(deviceService)\""
    nonisolated public static let cleanUp =
        "Check the places in the app. Then revoke the device \"\(deviceName)\" on the server (openjournal devices, then openjournal revoke <id>) and delete the device token: security delete-generic-password -s \"\(deviceService)\""
    /// `cleanUp` when the device token is not in the Keychain: without it, every run pairs a new device.
    nonisolated public static let cleanUpWithoutToken =
        "Check the places in the app. Then revoke every \"\(deviceName)\" device on the server (openjournal devices, then openjournal revoke <id>)."
    /// The last line after an error past the device token step, and after a commit whose push
    /// found a restored server: the device and the token stay for the rerun.
    nonisolated public static let rerunOrCleanUp =
        "The device token stays in the Keychain (\(deviceService)) for a rerun. If you do not run again, revoke the device \"\(deviceName)\" on the server (openjournal devices, then openjournal revoke <id>) and delete the device token: security delete-generic-password -s \"\(deviceService)\""
    /// `rerunOrCleanUp` when the device token is not in the Keychain: without it, every run pairs a new device.
    nonisolated public static let rerunOrCleanUpWithoutToken =
        "If you do not run again, revoke every \"\(deviceName)\" device on the server (openjournal devices, then openjournal revoke <id>)."
    /// Said before the last line when the pull of the push found a restored server.
    nonisolated public static let restoredDuringRun =
        "The server was restored from a backup during the run. Check the places in the app, then run the same command again."

    nonisolated public static func leftLine(_ count: Int) -> String {
        "\(count) entries did not get their places (see the counts above). For a conflict copy, delete in the app the extra copy that has the new places. Then run the same command again. Keep the device and the token for that run."
    }

    /// What the run reached, for `closingLine(after:)`.
    @MainActor private final class Reached {
        /// Nil until the device token is known; then whether it is in the Keychain.
        var tokenKept: Bool?
    }

    private let options: PlacesOptions
    private let dependencies: PlacesDependencies
    private let reached = Reached()

    public init(options: PlacesOptions, dependencies: PlacesDependencies) {
        self.options = options
        self.dependencies = dependencies
    }

    private func say(_ line: String) { dependencies.say(line) }

    /// The line to print after the message of an error that `run()` threw: once this Mac has a
    /// device token for the server, `rerunOrCleanUp` (`rerunOrCleanUpWithoutToken` when the token
    /// is not in the Keychain): the device and the token stay for the rerun. Nil before that, and
    /// for `deviceRevoked` (no token, and the device is revoked) and `notAllSent` (its last line
    /// says to keep the device and the token).
    public func closingLine(after error: any Error) -> String? {
        guard let kept = reached.tokenKept else { return nil }
        switch error as? PlacesRunError {
        case .deviceRevoked?, .notAllSent?: return nil
        default: return kept ? Self.rerunOrCleanUp : Self.rerunOrCleanUpWithoutToken
        }
    }

    public func run() async throws -> PlacesSummary {
        reached.tokenKept = nil
        // (1) Before anything else: a bad file spends no invite.
        let timeline = try TimelineReader.read(files: options.timelines)
        // (2)
        let work = try PlacesWorkFolder(dependencies.workFolder)
        defer { work.release() }
        // (3)
        let serverKey = MatchOptions.serverKey(options.server)
        let (token, kept) = try await deviceToken(serverKey: serverKey)
        reached.tokenKept = kept
        let server = dependencies.connect(options.server, token)
        do {
            // (4)
            guard let keyring = try await server.keyring() else { throw PlacesRunError.noKeyring }
            guard
                let key = try RecoveryKeyPrompt.unlock(
                    keyring, readSecret: dependencies.readSecret, say: dependencies.say)
            else { throw PlacesRunError.recoveryKeyRejected }

            // (5) A dry run's sync can never write.
            let store = try LocalStore(directory: work.store)
            let api: any JournalAPI = options.commit ? server : ReadOnlyJournalAPI(server)
            let repository = JournalRepository(store: store, engine: SyncEngine(api: api, store: store), key: key)
            if let error = await repository.sync() { throw error }

            // (6) An entry whose newer server revision this key cannot open shows its older version:
            // it counts with the entries that do not open and never gets an edit.
            var readable: [Entry] = []
            var unreadable = repository.unreadableCount
            for entry in repository.entries {
                if await repository.hasUnreadableRevision(entry.id) {
                    unreadable += 1
                } else {
                    readable.append(entry)
                }
            }
            let plan = PlacePlanner.plan(entries: readable, unreadable: unreadable, visits: timeline.visits)
            say(timeline.counts.line)
            for line in plan.counts.lines { say(line) }

            // (7)
            guard options.commit else {
                say(PlaceNamer.dryRunLine(plan))
                say(Self.dryRunDone)
                if kept { say(Self.tokenStays) }
                return PlacesSummary(timeline: timeline.counts, plan: plan.counts)
            }

            // (8)
            var summary = PlacesSummary(timeline: timeline.counts, plan: plan.counts)
            var restored = false
            if !plan.entries.isEmpty {
                let namer = PlaceNamer(
                    geocoder: dependencies.geocoder, clock: dependencies.clock, progress: dependencies.say)
                let named = try await namer.name(plan)
                summary.naming = named.counts
                say(named.counts.line)
                // The repository of the plan: its revision checks keep every app edit since.
                let outcome = try await PlacesEditor.apply(named.edits, repository: repository)
                summary.edits = outcome.counts
                say(outcome.counts.line)
                if let pushError = outcome.pushError {
                    if pushError as? OpenJournalAPIError == .unauthorized { throw pushError }
                    say(Self.leftLine(outcome.counts.left))
                    throw PlacesRunError.notAllSent(outcome.counts.notSent)
                }
                restored = outcome.restored
            }

            // (9) The cleanup line only after a commit that ended with nothing left and no restore.
            let left = summary.edits?.left ?? 0
            if restored {
                if left > 0 { say(Self.leftLine(left)) }
                say(Self.restoredDuringRun)
                say(kept ? Self.rerunOrCleanUp : Self.rerunOrCleanUpWithoutToken)
            } else {
                say(left == 0 ? (kept ? Self.cleanUp : Self.cleanUpWithoutToken) : Self.leftLine(left))
            }
            return summary
        } catch OpenJournalAPIError.unauthorized {
            // The device was revoked: a token that no longer works is of no use.
            try? dependencies.secrets.delete(service: Self.deviceService, account: serverKey)
            reached.tokenKept = false
            throw PlacesRunError.deviceRevoked
        }
    }

    /// The stored device token, or a new one from the invite (paired as "Mac places" and kept in
    /// the Keychain). `kept`: the token is in the Keychain for a later run.
    private func deviceToken(serverKey: String) async throws -> (token: String, kept: Bool) {
        let pairing = DevicePairing(
            service: Self.deviceService, deviceName: Self.deviceName, revokeWhen: "when you are done",
            secrets: dependencies.secrets, say: dependencies.say)
        let connect = dependencies.connect
        let server = options.server
        do {
            return try await pairing.token(serverKey: serverKey, invite: options.invite) { code, name in
                try await connect(server, nil).pair(code: code, deviceName: name)
            }
        } catch DevicePairingError.needsInvite {
            throw PlacesRunError.needsInvite
        } catch DevicePairingError.inviteRejected {
            throw PlacesRunError.inviteRejected
        }
    }
}

/// The console line for each error a places run can stop with: fixed text, and at most a count, a
/// file number or a status number. An error's own description is never used: a `URLError` holds
/// the server's URL, and other errors can hold a path or an id.
public enum PlacesMessages {
    static let rerun = "A rerun is safe: run the same command again."

    public static func message(for error: any Error) -> String {
        switch error {
        case let error as PlacesRunError: return message(error)
        case let error as UsageError: return error.message
        case let error as TimelineError:
            switch error {
            case .unreadableFile(let index):
                return
                    "Timeline file \(index) cannot be read or is not a Google Maps Timeline export (see README). Nothing was changed."
            case .noVisits:
                return
                    "The Timeline files hold no visit of 20 minutes or more with probability 0.5 or more. Nothing was changed."
            }
        case let error as NamingError:
            switch error {
            case .geocoderUnavailable(let lookups):
                return
                    "Apple reverse geocoding did not answer (\(lookups) places looked up). Nothing was sent. Check the network, then run again later."
            }
        case is HiddenPromptError:
            return "Run the command in Terminal: the recovery key is typed at a hidden prompt."
        case let error as PlacesWriteError:
            switch error {
            case .writeInDryRun: return "The dry run stopped before a write. Nothing was sent. \(rerun)"
            case .serverRestored:
                return
                    "The OpenJournal server was restored from a backup during the run. No places were added. Open the app and let it sync, then run the same command again."
            }
        case let error as OpenJournalAPIError: return message(error)
        case let error as URLError:
            return "The network or the server did not answer (URLError \(error.code.rawValue)). \(rerun)"
        case let error as SecretStoreError:
            switch error {
            case .keychain(let status): return "The Keychain refused the request (status \(status))."
            }
        case is LocalStoreError:
            return "The sealed store in the temporary folder cannot be used. Nothing was sent. \(rerun)"
        case is CancellationError:
            return "Stopped. \(rerun)"
        default:
            return "The places run stopped with an unexpected error. \(rerun)"
        }
    }

    /// The texts of `needsInvite`, `inviteRejected`, `deviceRevoked`, `noKeyring` and
    /// `recoveryKeyRejected` are the import's.
    static func message(_ error: PlacesRunError) -> String {
        switch error {
        case .needsInvite: return ImportMessages.message(ImportRunError.needsInvite)
        case .inviteRejected: return ImportMessages.message(ImportRunError.inviteRejected)
        case .deviceRevoked: return ImportMessages.message(ImportRunError.deviceRevoked)
        case .noKeyring: return ImportMessages.message(ImportRunError.noKeyring)
        case .recoveryKeyRejected: return ImportMessages.message(ImportRunError.recoveryKeyRejected)
        case .busy: return "Another places run is going on. Nothing was changed. Wait until it ends, then run again."
        case .workFolder: return "Cannot use the folder openjournal-places in the temporary folder of this Mac."
        case .notAllSent(let count): return "The push stopped: \(count) entries were not sent. \(rerun)"
        }
    }

    static func message(_ error: OpenJournalAPIError) -> String {
        switch error {
        case .unauthorized: return message(PlacesRunError.deviceRevoked)
        case .invalidInvite, .pairingLocked: return message(PlacesRunError.inviteRejected)
        case .feedChanged, .addressChanged:
            return "The OpenJournal server was restored or reset, or the network changed, during the run. \(rerun)"
        case .http(let status): return "The OpenJournal server answered HTTP \(status). \(rerun)"
        case .notFound, .exists, .tooLarge, .conflict, .badRequest, .invalidResponse:
            return "The OpenJournal server gave an answer the command does not expect. \(rerun)"
        }
    }
}
