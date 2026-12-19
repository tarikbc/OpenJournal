import Foundation
import LocalAuthentication
import Observation
import OpenJournalCore

/// What the setup flow needs from the OpenJournal server: pairing, and the keyring (`KeyringServer`).
protocol SetupServer: KeyringServer {
    func pair(code: String, deviceName: String) async throws -> PairResult
}

/// What the setup flow needs from Immich.
protocol ImmichProbe: Sendable {
    func serverVersion() async throws -> String
    /// Throws `ImmichError.unauthorized` or `.forbidden` when the key lacks the needed permissions.
    func checkAccess() async throws
}

extension OpenJournalClient: SetupServer {}

extension ImmichClient: ImmichProbe {
    /// `serverVersion()` is a public endpoint and does not check the key, so this runs a real asset search.
    func checkAccess() async throws {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        _ = try await assets(on: DayWindow(day: formatter.string(from: Date())))
    }
}

@MainActor
@Observable
final class SetupFlow {
    enum Step: Equatable {
        case server
        case immich
        case choose(hasKeyring: Bool)
        case showRecoveryKey
        case restore
        case done
    }

    static let vaultMessage = "Could not save the key on this iPhone. Turn on a passcode and Face ID."
    nonisolated static let immichVersionMessage = "This Immich version is not supported. OpenJournal needs Immich 3 or 4."
    nonisolated static let immichRefusedMessage = "Immich refused the key. Check that it has asset.read and asset.view."
    nonisolated static let immichUnreachableMessage = "Could not reach Immich."
    nonisolated static let serverMessage = "Could not reach the server."
    static let noJournalMessage = "This server has no journal yet."
    static let noJournalOnLockMessage =
        "This server has no journal. Your entries stay on this iPhone; set up the server again from its backup."
    /// Shown with a server keyring that no one can open yet: setup stopped before the recovery key was saved.
    static let keyringResetHint =
        "Made a new journal and never saved its key? While it is still empty, run `openjournal keyring-reset` on the server."
    /// The server refused this iPhone's token (401): the device was revoked, or the server was restored from a
    /// snapshot taken before this iPhone paired.
    nonisolated static let unpairedMessage =
        "This iPhone is no longer paired with the server. Your entries are safe on this iPhone."
    static let invalidInviteMessage = "This invite code is not valid or has expired."
    static let pairingLockedMessage = "Too many wrong codes. Make a new invite on the server."

    private(set) var step: Step
    private(set) var errorMessage: String?
    private(set) var isWorking = false
    /// True after a restore found no journal on the server: the user may make a new one.
    private(set) var offersNewJournal = false
    /// Shown only on `.showRecoveryKey`.
    var pendingRecoveryKey: RecoveryKey? { step == .showRecoveryKey ? pending?.recovery : nil }
    /// The restore screen can go back to the choice when the user came from it.
    var canGoBack: Bool { cameFromChoose }
    /// A restore screen at launch has no choice to go back to (for example, the app was closed on the recovery-key
    /// screen after the keyring upload). It shows `keyringResetHint` and a Back that reads the server's keyring
    /// first (`returnToChoose()`). Not in the lock screen's recovery flow, which never makes a new journal.
    var canReturnToChoose: Bool { step == .restore && !cameFromChoose && allowsNewJournal }
    /// A journal key, recovery key and keyring made by `createNewJournal()` and not yet stored or dropped. They stay
    /// while the user looks at the restore screen, so a create whose answer was lost can still continue.
    var holdsPendingJournal: Bool { pending != nil }

    private struct Pending {
        let journalKey: JournalKey
        let recovery: RecoveryKey
        let keyring: Keyring
    }

    private struct VaultFailure: Error {}
    private struct NotPaired: Error {}

    private let vault: KeyVault
    private var config: AppConfig
    private let makeServer: @Sendable (URL, String?) -> SetupServer
    private let makeImmich: @Sendable (URL, String) -> ImmichProbe
    private let endpoints: EndpointFactory
    /// The app's network changes: a home proof from one network is never used on the next.
    let network: NetworkGeneration?
    private let canKeepBiometricKey: @Sendable () -> Bool
    /// False for a flow opened from the lock screen, or when this iPhone holds entries: a new journal would replace
    /// the key that opens them.
    let allowsNewJournal: Bool
    private var hasKeyring = false
    private var pairedServerURL: URL?
    private var pending: Pending?
    private var cameFromChoose = false
    /// Picks the server's home or away address. Kept while the addresses and the pairing stay the same.
    private var serverSelector: (selector: EndpointSelector, away: URL, home: URL?, deviceId: String, token: String)?

    init(
        start: Step = .server,
        allowsNewJournal: Bool = true,
        vault: KeyVault,
        config: AppConfig,
        makeServer: @escaping @Sendable (URL, String?) -> SetupServer = { OpenJournalClient(baseURL: $0, token: $1) },
        makeImmich: @escaping @Sendable (URL, String) -> ImmichProbe = { ImmichClient(baseURL: $0, apiKey: $1) },
        endpoints: EndpointFactory = EndpointFactory(),
        network: NetworkGeneration? = nil,
        canKeepBiometricKey: @escaping @Sendable () -> Bool = {
            var error: NSError?
            return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        }
    ) {
        self.step = start
        self.allowsNewJournal = allowsNewJournal
        self.vault = vault
        self.config = config
        self.makeServer = makeServer
        self.makeImmich = makeImmich
        self.endpoints = endpoints
        self.network = network
        self.canKeepBiometricKey = canKeepBiometricKey
        // A used invite must never be sent again after a relaunch.
        if let token = (try? vault.secret(.deviceToken)) ?? nil, !token.isEmpty {
            pairedServerURL = config.serverURL
        }
    }

    // MARK: Server

    /// `url` is the away address. `homeURL` (optional, `HomeAddress` rule) is used instead once it proves it is this
    /// iPhone's server, which needs the token: pairing itself always uses the away address.
    func connectServer(url: URL, homeURL: URL? = nil, inviteCode: String, deviceName: String) async {
        guard begin() else { return }
        defer { isWorking = false }
        guard Self.isAllowed(url) else { return fail("Use an https:// address.") }
        let homeURL = homeURL.map(HomeAddress.normalized)
        if let homeURL, let error = HomeAddressError.check(homeURL) { return fail(error.message) }
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            // An invite works once. After a failed keyring read the retry must not pair again.
            if pairedServerURL != url {
                let result = try await makeServer(url, nil).pair(code: code, deviceName: deviceName)
                try vaultOp {
                    try vault.store(result.token, for: .deviceToken)
                }
                config.serverURL = url
                config.deviceId = result.deviceId
                pairedServerURL = url
            }
            config.serverHomeURL = homeURL
            hasKeyring = try await withServer { try await $0.keyring() } != nil
            step = .immich
        } catch OpenJournalAPIError.unauthorized {
            // The server does not know this token (device revoked, or a new database). Pair again.
            pairedServerURL = nil
            try? vault.store("", for: .deviceToken)
            fail("This iPhone is no longer paired. Enter a new invite code.")
        } catch {
            fail(message(for: error, pairing: true))
        }
    }

    /// The server address stored by an earlier pairing.
    var storedServerURL: URL? { config.serverURL }

    /// The server's home address stored by an earlier pairing.
    var storedServerHomeURL: URL? { config.serverHomeURL }

    /// The address was empty or not a URL.
    func rejectAddress() {
        errorMessage = "Use an https:// address."
    }

    /// The home address field holds text that cannot be a home address.
    func rejectHomeAddress(_ error: HomeAddressError) {
        errorMessage = error.message
    }

    // MARK: Immich

    /// `url` is the away address. `homeURL` (optional, `HomeAddress` rule) is used instead only on the host of the
    /// server's proven home address (`EndpointFactory`).
    func connectImmich(url: URL, homeURL: URL? = nil, apiKey: String) async {
        guard begin() else { return }
        defer { isWorking = false }
        guard Self.isAllowed(url) else { return fail("Use an https:// address.") }
        let homeURL = homeURL.map(HomeAddress.normalized)
        if let homeURL, let error = HomeAddressError.check(homeURL) { return fail(error.message) }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let makeImmich = self.makeImmich
        let selector: EndpointSelector
        if let server = try? pairedServerSelector() {
            selector = endpoints.immichSelector(away: url, home: homeURL, server: server)
        } else {
            selector = EndpointSelector(away: url, home: nil, probe: { _ in false })
        }
        let immich: FailoverEndpoint<any ImmichProbe> = FailoverEndpoint(selector: selector) { makeImmich($0, key) }
        if let problem = await Self.immichKeyProblem(immich) { return fail(problem) }
        do {
            try vaultOp { try vault.store(key, for: .immichAPIKey) }
        } catch {
            return fail(Self.vaultMessage)
        }
        config.immichURL = url
        config.immichHomeURL = homeURL
        cameFromChoose = true
        step = .choose(hasKeyring: hasKeyring)
    }

    /// Checks an Immich key before it is stored (setup, and Settings › Change Immich key): Immich 3 or 4, then a real
    /// asset search with the key. Both calls only read. Nil when the key works, else the message to show.
    nonisolated static func immichKeyProblem(_ immich: FailoverEndpoint<any ImmichProbe>) async -> String? {
        do {
            guard isSupportedImmich(try await immich.perform({ try await $0.serverVersion() })) else {
                return immichVersionMessage
            }
            try await immich.perform { try await $0.checkAccess() }
            return nil
        } catch ImmichError.unauthorized, ImmichError.forbidden {
            return immichRefusedMessage
        } catch {
            return immichUnreachableMessage
        }
    }

    /// The Immich majors whose API OpenJournal uses unchanged: 3 and 4 ("4.0.0"). 2 and below, 5 and up, and a
    /// version without a number are refused.
    nonisolated static func isSupportedImmich(_ version: String) -> Bool {
        guard let major = version.split(separator: ".", omittingEmptySubsequences: false).first.flatMap({ Int($0) })
        else { return false }
        return (3...4).contains(major)
    }

    // MARK: Journal

    /// Makes a journal key and a recovery key and uploads the wrapped keyring. The journal key stays in memory
    /// until `confirmRecoveryKeySaved()`. Returns nil when no recovery key can be shown.
    func createNewJournal() async -> RecoveryKey? {
        guard case .choose(hasKeyring: false) = step, begin() else { return nil }
        defer { isWorking = false }
        guard allowsNewJournal else {
            fail(Self.noJournalOnLockMessage)
            return nil
        }
        guard canKeepBiometricKey() else {
            fail("Turn on a passcode and Face ID first.")
            return nil
        }
        do {
            if pending == nil {
                let journalKey = JournalKey.generate()
                let recovery = RecoveryKey.generate()
                pending = Pending(
                    journalKey: journalKey, recovery: recovery,
                    keyring: try Keyring.wrap(journalKey, with: recovery))
            }
            guard let current = pending else { return nil }
            do {
                try await withServer { try await $0.createKeyring(current.keyring) }
            } catch OpenJournalAPIError.exists {
                // Our own earlier upload (lost response), or another device was faster.
                if try await withServer({ try await $0.keyring() }) != current.keyring {
                    pending = nil
                    hasKeyring = true
                    step = .choose(hasKeyring: true)
                    return nil
                }
            }
            step = .showRecoveryKey
            return current.recovery
        } catch {
            // The pending values stay, so a retry uploads the same keyring.
            fail(message(for: error))
            return nil
        }
    }

    /// Stores the journal key on this iPhone. Call it only after the user saved the recovery key.
    func confirmRecoveryKeySaved() {
        guard step == .showRecoveryKey, let current = pending else { return }
        do {
            try vaultOp { try vault.storeJournalKey(current.journalKey) }
        } catch {
            return fail(Self.vaultMessage)
        }
        config.cachedKeyring = current.keyring
        errorMessage = nil
        pending = nil
        step = .done
    }

    /// Keeps a pending journal (see `holdsPendingJournal`): only a restore that works, a confirmed recovery key,
    /// or another device's keyring on the server drops it.
    func chooseRestore() {
        guard case .choose = step else { return }
        errorMessage = nil
        offersNewJournal = false
        step = .restore
    }

    func back() {
        guard step == .restore, cameFromChoose else { return }
        errorMessage = nil
        offersNewJournal = false
        step = .choose(hasKeyring: hasKeyring)
    }

    /// Back from a restore screen at launch (`canReturnToChoose`): reads whether the server has a keyring, then
    /// shows the choice. A failed read stays on the restore screen with a message.
    func returnToChoose() async {
        guard canReturnToChoose, begin() else { return }
        defer { isWorking = false }
        do {
            hasKeyring = try await withServer { try await $0.keyring() } != nil
        } catch {
            return fail(message(for: error))
        }
        offersNewJournal = false
        cameFromChoose = true
        step = .choose(hasKeyring: hasKeyring)
    }

    /// After a restore found no journal on the server.
    func startNewJournalInstead() {
        guard allowsNewJournal, step == .restore else { return }
        errorMessage = nil
        offersNewJournal = false
        hasKeyring = false
        cameFromChoose = true
        step = .choose(hasKeyring: false)
    }

    func restore(recoveryText: String) async {
        guard begin() else { return }
        defer { isWorking = false }
        offersNewJournal = false
        let recovery: RecoveryKey
        do {
            recovery = try RecoveryKey(parsing: recoveryText)
        } catch RecoveryKeyError.checksumMismatch {
            return fail("There is a typo in the recovery key.")
        } catch {
            return fail("This is not a recovery key.")
        }
        do {
            guard let keyring = try await withServer({ try await $0.keyring() }) else {
                guard allowsNewJournal else { return fail(Self.noJournalOnLockMessage) }
                offersNewJournal = true
                return fail(Self.noJournalMessage)
            }
            let journalKey: JournalKey
            do {
                journalKey = try keyring.unwrap(with: recovery)
            } catch {
                return fail("This recovery key does not open this journal.")
            }
            try vaultOp { try vault.storeJournalKey(journalKey) }
            config.cachedKeyring = keyring
            pending = nil
            step = .done
        } catch {
            fail(message(for: error))
        }
    }

    // MARK: Helpers

    private func begin() -> Bool {
        guard !isWorking else { return false }
        isWorking = true
        errorMessage = nil
        return true
    }

    private func fail(_ message: String) {
        errorMessage = message
    }

    private func vaultOp<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch { throw VaultFailure() }
    }

    private func message(for error: Error, pairing: Bool = false) -> String {
        switch error {
        case is VaultFailure: return Self.vaultMessage
        case is NotPaired: return "Pair this iPhone with the server again."
        case OpenJournalAPIError.unauthorized: return Self.unpairedMessage
        case _ where pairing: return Self.pairingMessage(for: error)
        default: return Self.serverMessage
        }
    }

    /// The message for a failed pairing and the reads after it (setup's server step, Settings › Pair again).
    static func pairingMessage(for error: Error) -> String {
        switch error {
        case OpenJournalAPIError.invalidInvite: invalidInviteMessage
        case OpenJournalAPIError.pairingLocked: pairingLockedMessage
        case OpenJournalAPIError.unauthorized: unpairedMessage
        default: serverMessage
        }
    }

    /// Runs `operation` with the paired server at its proven home address, else at its away address.
    private func withServer<T: Sendable>(_ operation: @Sendable (SetupServer) async throws -> T) async throws -> T {
        let token = try pairedToken()
        let makeServer = self.makeServer
        let server = FailoverEndpoint(selector: try pairedServerSelector()) { makeServer($0, token) }
        return try await server.perform(operation)
    }

    private func pairedToken() throws -> String {
        let token = try vaultOp { try vault.secret(.deviceToken) }
        guard let token, !token.isEmpty else { throw NotPaired() }
        return token
    }

    /// The selector for the stored server addresses and pairing.
    private func pairedServerSelector() throws -> EndpointSelector {
        guard let away = config.serverURL else { throw NotPaired() }
        let token = try pairedToken()
        let home = config.serverHomeURL
        let deviceId = config.deviceId ?? ""
        if let cached = serverSelector, cached.away == away, cached.home == home, cached.deviceId == deviceId,
            cached.token == token
        {
            return cached.selector
        }
        let selector = endpoints.serverSelector(
            away: away, home: home, deviceId: deviceId, token: token, network: network)
        serverSelector = (selector, away, home, deviceId, token)
        return selector
    }

    /// `https` always. `http` only for local development. No user or password in the address.
    static func isAllowed(_ url: URL) -> Bool {
        guard let host = url.host(), !host.isEmpty, url.user() == nil, url.password() == nil else { return false }
        switch url.scheme?.lowercased() {
        case "https": return true
        case "http": return host == "localhost" || host == "127.0.0.1"
        default: return false
        }
    }
}
