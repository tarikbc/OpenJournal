import Foundation
import Observation
import OpenJournalCore

/// What the setup flow needs from the OpenJournal server.
protocol SetupServer: Sendable {
    func pair(code: String, deviceName: String) async throws -> PairResult
    func keyring() async throws -> Keyring?
    func createKeyring(_ keyring: Keyring) async throws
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

    private(set) var step: Step
    private(set) var errorMessage: String?
    private(set) var isWorking = false
    /// Held only while `.showRecoveryKey` is shown.
    private(set) var pendingRecoveryKey: RecoveryKey?

    private let vault: KeyVault
    private var config: AppConfig
    private let makeServer: @Sendable (URL, String?) -> SetupServer
    private let makeImmich: @Sendable (URL, String) -> ImmichProbe
    private var hasKeyring = false
    private var pairedServerURL: URL?

    init(
        start: Step = .server,
        vault: KeyVault,
        config: AppConfig,
        makeServer: @escaping @Sendable (URL, String?) -> SetupServer = { OpenJournalClient(baseURL: $0, token: $1) },
        makeImmich: @escaping @Sendable (URL, String) -> ImmichProbe = { ImmichClient(baseURL: $0, apiKey: $1) }
    ) {
        self.step = start
        self.vault = vault
        self.config = config
        self.makeServer = makeServer
        self.makeImmich = makeImmich
    }

    // MARK: Server

    func connectServer(url: URL, inviteCode: String, deviceName: String) async {
        guard begin() else { return }
        defer { isWorking = false }
        guard Self.isAllowed(url) else { return fail("Use an https:// address.") }
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            // An invite works once. After a failed keyring read the retry must not pair again.
            if pairedServerURL != url {
                let result = try await makeServer(url, nil).pair(code: code, deviceName: deviceName)
                try vault.store(result.token, for: .deviceToken)
                config.serverURL = url
                config.deviceId = result.deviceId
                pairedServerURL = url
            }
            guard let token = try vault.secret(.deviceToken) else { return fail("Could not reach the server.") }
            hasKeyring = try await makeServer(url, token).keyring() != nil
            step = .immich
        } catch let error as OpenJournalAPIError {
            switch error {
            case .invalidInvite: fail("This invite code is not valid or has expired.")
            case .pairingLocked: fail("Too many wrong codes. Make a new invite on the server.")
            default: fail("Could not reach the server.")
            }
        } catch {
            fail("Could not reach the server.")
        }
    }

    // MARK: Immich

    func connectImmich(url: URL, apiKey: String) async {
        guard begin() else { return }
        defer { isWorking = false }
        guard Self.isAllowed(url) else { return fail("Use an https:// address.") }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let probe = makeImmich(url, key)
        do {
            guard try await probe.serverVersion().hasPrefix("3.") else {
                return fail("This Immich version is not supported. OpenJournal needs Immich 3.")
            }
            try await probe.checkAccess()
            try vault.store(key, for: .immichAPIKey)
            config.immichURL = url
            step = .choose(hasKeyring: hasKeyring)
        } catch ImmichError.unauthorized, ImmichError.forbidden {
            fail("Immich refused the key. Check that it has asset.read and asset.view.")
        } catch {
            fail("Could not reach Immich.")
        }
    }

    // MARK: Journal

    /// Makes a journal key and a recovery key. Returns nil when a journal already exists.
    func createNewJournal() async -> RecoveryKey? {
        guard case .choose(hasKeyring: false) = step, begin() else { return nil }
        defer { isWorking = false }
        guard let server = authenticatedServer() else {
            fail("Could not reach the server.")
            return nil
        }
        do {
            let journalKey = JournalKey.generate()
            let recovery = RecoveryKey.generate()
            try await server.createKeyring(try Keyring.wrap(journalKey, with: recovery))
            try vault.storeJournalKey(journalKey)
            pendingRecoveryKey = recovery
            step = .showRecoveryKey
            return recovery
        } catch OpenJournalAPIError.exists {
            // Another device was faster. Never replace its keyring.
            hasKeyring = true
            step = .choose(hasKeyring: true)
            return nil
        } catch {
            fail("Could not reach the server.")
            return nil
        }
    }

    func confirmRecoveryKeySaved() {
        guard step == .showRecoveryKey else { return }
        pendingRecoveryKey = nil
        step = .done
    }

    func chooseRestore() {
        guard case .choose = step else { return }
        errorMessage = nil
        step = .restore
    }

    func restore(recoveryText: String) async {
        guard begin() else { return }
        defer { isWorking = false }
        let recovery: RecoveryKey
        do {
            recovery = try RecoveryKey(parsing: recoveryText)
        } catch RecoveryKeyError.checksumMismatch {
            return fail("There is a typo in the recovery key.")
        } catch {
            return fail("This is not a recovery key.")
        }
        guard let server = authenticatedServer() else { return fail("Could not reach the server.") }
        do {
            guard let keyring = try await server.keyring() else { return fail("This server has no journal yet.") }
            let journalKey: JournalKey
            do {
                journalKey = try keyring.unwrap(with: recovery)
            } catch {
                return fail("This recovery key does not open this journal.")
            }
            try vault.storeJournalKey(journalKey)
            step = .done
        } catch {
            fail("Could not reach the server.")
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

    private func authenticatedServer() -> SetupServer? {
        guard let url = config.serverURL, let token = try? vault.secret(.deviceToken), !token.isEmpty else { return nil }
        return makeServer(url, token)
    }

    /// `https` always. `http` only for local development.
    static func isAllowed(_ url: URL) -> Bool {
        guard let host = url.host(), !host.isEmpty else { return false }
        switch url.scheme?.lowercased() {
        case "https": return true
        case "http": return host == "localhost" || host == "127.0.0.1"
        default: return false
        }
    }
}
