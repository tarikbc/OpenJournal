import Foundation
import Observation
import OpenJournalCore

/// What the keyring keeper needs from the OpenJournal server: its keyring (the journal key wrapped with the recovery
/// key).
protocol KeyringServer: Sendable {
    /// Nil when the server has no keyring.
    func keyring() async throws -> Keyring?
    /// Stores the keyring once: throws `OpenJournalAPIError.exists` when the server already has one, and never replaces
    /// it.
    func createKeyring(_ keyring: Keyring) async throws
}

extension OpenJournalClient: KeyringServer {}

/// Keeps the server's keyring, and checks a typed recovery key (Settings › Check recovery key).
///
/// The app keeps a copy of the keyring the server had (`AppConfig.cachedKeyring`). It is not secret: only the recovery
/// key opens it. When the server lost its keyring (a restore to a time before setup), `ensureOnServer()` puts that copy
/// back. A phone set up before the copy existed takes the first keyring it reads from the server as its copy.
///
/// Nothing here uploads over a keyring the server has (the server refuses that too). A keyring made from a typed
/// recovery key goes up only when no keyring exists anywhere, the key passes its checksum, and it was typed twice the
/// same; when a keyring exists, the typed key must open it to this journal's key, and that keyring is what goes back.
/// The typed text and the journal key live only for one `check` call: never in a property, UserDefaults or a log.
@MainActor @Observable
final class KeyringKeeper {
    enum Status: Equatable {
        /// Not read yet since the app started.
        case unknown
        /// The server has this iPhone's keyring (or the first one read, which became the copy).
        case onServer
        /// The server had no keyring: this iPhone put it back.
        case putBack
        /// The server has no keyring, and this iPhone has no copy.
        case missing
        /// The server holds another keyring than this iPhone's copy.
        case otherJournal
    }

    enum CheckResult: Equatable {
        case opens, putBack, wrongKey, typo, notAKey, offline
        /// No keyring exists anywhere: the key must be typed again before it becomes the way back.
        case typeAgain
        /// The key and the key typed again differ: nothing was uploaded.
        case keysDiffer
    }

    private(set) var status: Status = .unknown

    @ObservationIgnored private var config: AppConfig
    /// The server on its selector with the stored token. Throws when this iPhone is not paired.
    @ObservationIgnored private let server: @MainActor () throws -> FailoverEndpoint<any KeyringServer>
    /// One read-and-decide at a time, so the check after a sync and a typed check never race on the status.
    @ObservationIgnored private var isBusy = false
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

    init(config: AppConfig, server: @escaping @MainActor () throws -> FailoverEndpoint<any KeyringServer>) {
        self.config = config
        self.server = server
    }

    /// Keeps `keyring` as this iPhone's copy: only a keyring the server has, or has just taken.
    func remember(_ keyring: Keyring) {
        config.cachedKeyring = keyring
    }

    /// Reads the server's keyring. The first one read becomes the copy when there is none; one that differs from the
    /// copy is another journal's. None on the server: the copy goes back, else the keyring is missing. A failure
    /// (offline, not paired) leaves the status as it was.
    func ensureOnServer() async {
        await begin()
        defer { end() }
        let cached = config.cachedKeyring
        do {
            if let onServer = try await read() {
                if cached == nil { remember(onServer) }
                status = cached == nil || cached == onServer ? .onServer : .otherJournal
                return
            }
            guard let cached else {
                status = .missing
                return
            }
            guard !Task.isCancelled else { return }
            do {
                try await create(cached)
                status = .putBack
            } catch OpenJournalAPIError.exists {
                // Another device put a keyring there since the read: compare with it.
                guard let onServer = try await read() else { return }
                status = onServer == cached ? .onServer : .otherJournal
            }
        } catch {
            // The status stays.
        }
    }

    /// Checks the typed recovery key (`again`: the same key typed a second time, when asked for) against the server's
    /// keyring, else this iPhone's copy. The key opens the journal only when it unwraps a keyring to `journalKey`. A
    /// keyring that opens replaces the copy; the copy goes back when the server has none. Only when no keyring exists
    /// anywhere does the key make a new one: after `.typeAgain`, with `again` the same key.
    func check(recoveryText: String, again: String? = nil, journalKey: JournalKey) async -> CheckResult {
        let recovery: RecoveryKey
        do {
            recovery = try RecoveryKey(parsing: recoveryText)
        } catch RecoveryKeyError.checksumMismatch {
            return .typo
        } catch {
            return .notAKey
        }
        let opens: (Keyring) -> Bool = { keyring in
            guard let key = try? keyring.unwrap(with: recovery) else { return false }
            return key.rawRepresentation == journalKey.rawRepresentation && key.keyVersion == journalKey.keyVersion
        }
        await begin()
        defer { end() }
        let cached = config.cachedKeyring
        let onServer: Keyring?
        do {
            onServer = try await read()
        } catch {
            // The server cannot answer: the copy alone can tell.
            guard let cached else { return .offline }
            return opens(cached) ? .opens : .wrongKey
        }
        // The journal locked during the read (`AppModel.lockNow()` cancels the check): no compare, no copy kept, no
        // upload.
        guard !Task.isCancelled else { return .offline }
        if let onServer { return compare(onServer, cached: cached, opens: opens) }
        if let cached {
            // Only the copy goes back, and only when the key opens it to this journal's key.
            return opens(cached) ? await putBack(cached, cached: cached, opens: opens) : .wrongKey
        }
        // No keyring anywhere: the typed key becomes the only way back into the journal.
        guard let again else {
            status = .missing
            return .typeAgain
        }
        guard let second = try? RecoveryKey(parsing: again), second.rawRepresentation == recovery.rawRepresentation
        else { return .keysDiffer }
        // Wrapping never fails with a valid key; if it did, nothing goes up and the check can run again.
        guard let keyring = try? Keyring.wrap(journalKey, with: recovery) else { return .offline }
        return await putBack(keyring, cached: nil, opens: opens)
    }

    // MARK: Helpers

    /// The server has `onServer`. A keyring that the key opens replaces the copy; the copy can still open with a key
    /// that does not open the server's (another journal's keyring there).
    private func compare(_ onServer: Keyring, cached: Keyring?, opens: (Keyring) -> Bool) -> CheckResult {
        if opens(onServer) {
            remember(onServer)
            status = .onServer
            return .opens
        }
        if let cached, cached != onServer, opens(cached) {
            // The key opens this iPhone's copy, and the server holds another journal's keyring.
            status = .otherJournal
            return .opens
        }
        return .wrongKey
    }

    /// Uploads `keyring` (the server has none), then keeps it as the copy. A server that took another keyring since
    /// the read refuses it: the check compares with that one instead.
    private func putBack(_ keyring: Keyring, cached: Keyring?, opens: (Keyring) -> Bool) async -> CheckResult {
        guard !Task.isCancelled else { return .offline }
        do {
            try await create(keyring)
            remember(keyring)
            status = .putBack
            return .putBack
        } catch OpenJournalAPIError.exists {
            guard let onServer = try? await read() else { return .offline }
            return compare(onServer, cached: cached, opens: opens)
        } catch {
            return .offline
        }
    }

    private func read() async throws -> Keyring? {
        try await server().perform { try await $0.keyring() }
    }

    private func create(_ keyring: Keyring) async throws {
        try await server().perform { try await $0.createKeyring(keyring) }
    }

    private func begin() async {
        guard isBusy else {
            isBusy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Hands the turn to the next caller, if any.
    private func end() {
        if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().resume() }
    }
}
