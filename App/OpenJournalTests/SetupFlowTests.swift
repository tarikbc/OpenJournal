import Foundation
import Testing
import OpenJournalCore
@testable import OpenJournal

@MainActor
struct SetupFlowTests {
    private final class FakeServer: SetupServer, @unchecked Sendable {
        private let lock = NSLock()
        private var _keyring: Keyring?
        private var _uploads: [Keyring] = []
        private var _pairError: Error?
        private var _createError: Error?
        private var _lastToken: String?
        private var _loseResponse = false
        private var _keyringError: Error?
        var keyringError: Error? {
            get { lock.withLock { _keyringError } }
            set { lock.withLock { _keyringError = newValue } }
        }
        var loseResponse: Bool {
            get { lock.withLock { _loseResponse } }
            set { lock.withLock { _loseResponse = newValue } }
        }

        var keyringOnServer: Keyring? {
            get { lock.withLock { _keyring } }
            set { lock.withLock { _keyring = newValue } }
        }
        var uploads: [Keyring] { lock.withLock { _uploads } }
        var pairError: Error? {
            get { lock.withLock { _pairError } }
            set { lock.withLock { _pairError = newValue } }
        }
        var createError: Error? {
            get { lock.withLock { _createError } }
            set { lock.withLock { _createError = newValue } }
        }
        var lastToken: String? { lock.withLock { _lastToken } }
        func record(token: String?) { lock.withLock { _lastToken = token } }

        private var _urls: [URL] = []
        private var _down: Set<URL> = []
        /// The address of each call, in order.
        var urls: [URL] { lock.withLock { _urls } }
        /// Calls to these addresses fail in transport.
        var down: Set<URL> {
            get { lock.withLock { _down } }
            set { lock.withLock { _down = newValue } }
        }

        /// The server as seen at `url`.
        func at(_ url: URL) -> SetupServer { Reached(url: url, server: self) }

        fileprivate func reach(_ url: URL) throws {
            let isDown = lock.withLock {
                _urls.append(url)
                return _down.contains(url)
            }
            if isDown { throw URLError(.cannotConnectToHost) }
        }

        private struct Reached: SetupServer {
            let url: URL
            let server: FakeServer
            func pair(code: String, deviceName: String) async throws -> PairResult {
                try server.reach(url)
                return try await server.pair(code: code, deviceName: deviceName)
            }
            func keyring() async throws -> Keyring? {
                try server.reach(url)
                return try await server.keyring()
            }
            func createKeyring(_ keyring: Keyring) async throws {
                try server.reach(url)
                try await server.createKeyring(keyring)
            }
        }

        func pair(code: String, deviceName: String) async throws -> PairResult {
            if let error = pairError { throw error }
            return try JSONDecoder().decode(
                PairResult.self, from: Data(#"{"deviceId":"device-1","token":"token-1"}"#.utf8))
        }
        func keyring() async throws -> Keyring? {
            if let error = keyringError { throw error }
            return keyringOnServer
        }
        func createKeyring(_ keyring: Keyring) async throws {
            if let error = createError { throw error }
            let lost: Bool = try lock.withLock {
                if _keyring != nil { throw OpenJournalAPIError.exists }
                _uploads.append(keyring)
                _keyring = keyring
                return _loseResponse
            }
            if lost { throw URLError(.networkConnectionLost) }
        }
    }

    private struct FakeImmich: ImmichProbe {
        var version = "3.0.1"
        var accessError: Error?
        func serverVersion() async throws -> String { version }
        func checkAccess() async throws { if let accessError { throw accessError } }
    }

    private final class FlakyVault: KeyVault, @unchecked Sendable {
        let inner = MemoryVault()
        private let lock = NSLock()
        private var _failStore = false
        var failStore: Bool {
            get { lock.withLock { _failStore } }
            set { lock.withLock { _failStore = newValue } }
        }
        func storeJournalKey(_ key: JournalKey) throws {
            if failStore { throw KeyVaultError.keychain(-1) }
            try inner.storeJournalKey(key)
        }
        func journalKey(reason: String) async throws -> JournalKey { try await inner.journalKey(reason: reason) }
        func hasJournalKey() -> Bool { inner.hasJournalKey() }
        func store(_ secret: String, for name: SecretName) throws {
            if failStore { throw KeyVaultError.keychain(-1) }
            try inner.store(secret, for: name)
        }
        func secret(_ name: SecretName) throws -> String? { try inner.secret(name) }
        func removeAll() throws { try inner.removeAll() }
    }

    /// Addresses in the order they were used.
    private final class URLLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [URL] = []
        var urls: [URL] { lock.withLock { _urls } }
        func append(_ url: URL) { lock.withLock { _urls.append(url) } }
    }

    private final class ProofLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _pairs: [String] = []
        var pairs: [String] { lock.withLock { _pairs } }
        func append(_ deviceId: String, _ token: String) { lock.withLock { _pairs.append("\(deviceId)/\(token)") } }
    }

    /// Whether the home addresses answer; a test may change it.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Bool
        init(_ value: Bool) { _value = value }
        var value: Bool {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
    }

    private struct Harness {
        let flow: SetupFlow
        let server: FakeServer
        let vault: FlakyVault
        let config: AppConfig
        let suite: String
        /// Addresses given to `makeImmich`.
        let immichURLs: URLLog
        /// Home addresses probed, for the server (proof) and for Immich (ping).
        let probes: URLLog
        /// The device id and token each server proof was made for.
        let proofs: ProofLog
        let homeAnswers: Flag
        let network: NetworkGeneration
        func cleanUp() { UserDefaults().removePersistentDomain(forName: suite) }
    }

    private func make(immich: FakeImmich = FakeImmich(), start: SetupFlow.Step = .server, canKeep: Bool = true, allowsNewJournal: Bool = true,
                      homeAnswers: Bool = true,
                      preload: ((FakeServer, FlakyVault, inout AppConfig) -> Void)? = nil) -> Harness {
        let suite = "oj.setup.tests.\(UUID().uuidString)"
        var config = AppConfig(defaults: UserDefaults(suiteName: suite)!)
        let server = FakeServer()
        let vault = FlakyVault()
        let immichURLs = URLLog()
        let probes = URLLog()
        let proofs = ProofLog()
        let answers = Flag(homeAnswers)
        let network = NetworkGeneration()
        preload?(server, vault, &config)
        let endpoints = EndpointFactory(
            makeServerProof: { deviceId, token in
                proofs.append(deviceId, token)
                return { probes.append($0); return answers.value }
            },
            immichPing: { probes.append($0); return answers.value })
        let flow = SetupFlow(
            start: start, allowsNewJournal: allowsNewJournal, vault: vault, config: config,
            makeServer: { url, token in server.record(token: token); return server.at(url) },
            makeImmich: { url, _ in immichURLs.append(url); return immich },
            endpoints: endpoints,
            network: network,
            canKeepBiometricKey: { canKeep })
        return Harness(
            flow: flow, server: server, vault: vault, config: config, suite: suite, immichURLs: immichURLs, probes: probes,
            proofs: proofs, homeAnswers: answers, network: network)
    }

    private let serverURL = URL(string: "https://journal.example.com")!
    private let immichURL = URL(string: "https://photos.example.com")!
    private let serverHome = URL(string: "http://journal.local:8097")!
    /// Immich on the same host as the server's home address: the only place its home address may be used.
    private let immichHome = URL(string: "http://journal.local:2283")!

    private func existingKeyring() throws -> (Keyring, RecoveryKey, JournalKey) {
        let key = JournalKey.generate()
        let recovery = RecoveryKey.generate()
        return (try Keyring.wrap(key, with: recovery), recovery, key)
    }

    private func reachChoose(_ h: Harness) async {
        await h.flow.connectServer(url: serverURL, inviteCode: "ABCD-1234", deviceName: "Test iPhone")
        await h.flow.connectImmich(url: immichURL, apiKey: "immich-key")
    }

    @Test func newJournalFlow() async throws {
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        #expect(h.flow.step == .choose(hasKeyring: false))
        let recovery = await h.flow.createNewJournal()
        #expect(recovery != nil)
        #expect(h.flow.step == .showRecoveryKey)
        #expect(!h.vault.hasJournalKey())
        #expect(h.server.uploads.count == 1)
        let unwrapped = try h.server.uploads[0].unwrap(with: try #require(recovery))
        h.flow.confirmRecoveryKeySaved()
        #expect(h.flow.step == .done)
        let stored = try await h.vault.journalKey(reason: "test")
        #expect(unwrapped.rawRepresentation == stored.rawRepresentation)
        #expect(h.flow.pendingRecoveryKey == nil)
        // Secrets live in the vault, URLs in the config.
        #expect(try h.vault.secret(.deviceToken) == "token-1")
        #expect(try h.vault.secret(.immichAPIKey) == "immich-key")
        #expect(h.config.serverURL == serverURL)
        #expect(h.config.immichURL == immichURL)
        #expect(h.config.deviceId == "device-1")
    }

    @Test func setupRemembersKeyring() async throws {
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        _ = await h.flow.createNewJournal()
        // Uploaded, but kept as the copy only once the recovery key is saved.
        #expect(h.config.cachedKeyring == nil)
        h.flow.confirmRecoveryKeySaved()
        #expect(h.flow.step == .done)
        #expect(h.server.uploads.count == 1)
        #expect(h.config.cachedKeyring == h.server.uploads.first)
    }

    @Test func restoreRemembersKeyring() async throws {
        let (keyring, recovery, _) = try existingKeyring()
        let h = make { server, _, _ in server.keyringOnServer = keyring }
        defer { h.cleanUp() }
        await reachChoose(h)
        h.flow.chooseRestore()
        await h.flow.restore(recoveryText: RecoveryKey.generate().displayText)
        #expect(h.config.cachedKeyring == nil)
        await h.flow.restore(recoveryText: recovery.displayText)
        #expect(h.flow.step == .done)
        #expect(h.config.cachedKeyring == keyring)
    }

    @Test func existingJournalAsksForRecoveryKey() async throws {
        let (keyring, recovery, key) = try existingKeyring()
        let h = make { server, _, _ in server.keyringOnServer = keyring }
        defer { h.cleanUp() }
        await reachChoose(h)
        #expect(h.flow.step == .choose(hasKeyring: true))
        #expect(await h.flow.createNewJournal() == nil)
        #expect(h.server.uploads.isEmpty)
        h.flow.chooseRestore()
        #expect(h.flow.step == .restore)
        await h.flow.restore(recoveryText: recovery.displayText)
        #expect(h.flow.step == .done)
        let stored = try await h.vault.journalKey(reason: "test")
        #expect(stored.rawRepresentation == key.rawRepresentation)
    }

    @Test func typoReportedAsTypo() async throws {
        let (keyring, recovery, _) = try existingKeyring()
        let h = make { server, _, _ in server.keyringOnServer = keyring }
        defer { h.cleanUp() }
        await reachChoose(h)
        h.flow.chooseRestore()
        var chars = Array(recovery.displayText)
        let i = chars.firstIndex { $0 != "-" }!
        chars[i] = chars[i] == "A" ? "B" : "A"
        await h.flow.restore(recoveryText: String(chars))
        #expect(h.flow.errorMessage == "There is a typo in the recovery key.")
        #expect(h.flow.step == .restore)
        #expect(!h.vault.hasJournalKey())
    }

    @Test func notARecoveryKey() async throws {
        let (keyring, _, _) = try existingKeyring()
        let h = make { server, _, _ in server.keyringOnServer = keyring }
        defer { h.cleanUp() }
        await reachChoose(h)
        h.flow.chooseRestore()
        await h.flow.restore(recoveryText: "hello")
        #expect(h.flow.errorMessage == "This is not a recovery key.")
    }

    @Test func wrongRecoveryKey() async throws {
        let (keyring, _, _) = try existingKeyring()
        let h = make { server, _, _ in server.keyringOnServer = keyring }
        defer { h.cleanUp() }
        await reachChoose(h)
        h.flow.chooseRestore()
        await h.flow.restore(recoveryText: RecoveryKey.generate().displayText)
        #expect(h.flow.errorMessage == "This recovery key does not open this journal.")
        #expect(h.flow.step == .restore)
        #expect(!h.vault.hasJournalKey())
    }

    @Test func raceCreatesNoSecondKeyring() async throws {
        let (theirs, _, _) = try existingKeyring()
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        // The faster device uploads after our check that the server was empty.
        h.server.keyringOnServer = theirs
        let recovery = await h.flow.createNewJournal()
        #expect(recovery == nil)
        #expect(h.flow.step == .choose(hasKeyring: true))
        #expect(h.server.uploads.isEmpty)
        #expect(h.server.keyringOnServer == theirs)
        #expect(!h.vault.hasJournalKey())
        #expect(h.flow.pendingRecoveryKey == nil)
    }

    @Test func storeFailureKeepsRecoveryKeyOnScreen() async throws {
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        let recovery = await h.flow.createNewJournal()
        #expect(recovery != nil)
        h.vault.failStore = true
        h.flow.confirmRecoveryKeySaved()
        #expect(h.flow.step == .showRecoveryKey)
        #expect(h.flow.pendingRecoveryKey != nil)
        #expect(h.flow.errorMessage == "Could not save the key on this iPhone. Turn on a passcode and Face ID.")
        h.vault.failStore = false
        h.flow.confirmRecoveryKeySaved()
        #expect(h.flow.step == .done)
        #expect(h.vault.hasJournalKey())
    }

    @Test func killBeforeConfirmDoesNotStoreKey() async throws {
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        _ = await h.flow.createNewJournal()
        #expect(h.flow.step == .showRecoveryKey)
        #expect(!h.vault.hasJournalKey())
        #expect(!h.config.isSetUp(vault: h.vault))
    }

    @Test func lostUploadResponseContinues() async throws {
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        h.server.loseResponse = true
        #expect(await h.flow.createNewJournal() == nil)
        #expect(h.flow.step == .choose(hasKeyring: false))
        #expect(h.flow.errorMessage == "Could not reach the server.")
        let recovery = await h.flow.createNewJournal()
        #expect(recovery != nil)
        #expect(h.flow.step == .showRecoveryKey)
        #expect(h.server.uploads.count == 1)
        let unwrapped = try h.server.uploads[0].unwrap(with: try #require(recovery))
        h.flow.confirmRecoveryKeySaved()
        let stored = try await h.vault.journalKey(reason: "test")
        #expect(unwrapped.rawRepresentation == stored.rawRepresentation)
    }

    @Test func noBiometryRefusesNewJournal() async throws {
        let h = make(canKeep: false)
        defer { h.cleanUp() }
        await reachChoose(h)
        #expect(await h.flow.createNewJournal() == nil)
        #expect(h.flow.errorMessage == "Turn on a passcode and Face ID first.")
        #expect(h.flow.step == .choose(hasKeyring: false))
        #expect(h.server.uploads.isEmpty)
    }

    @Test func restoreBackToChoose() async throws {
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        h.flow.chooseRestore()
        await h.flow.restore(recoveryText: RecoveryKey.generate().displayText)
        #expect(h.flow.errorMessage == "This server has no journal yet.")
        #expect(h.flow.offersNewJournal)
        h.flow.back()
        #expect(h.flow.step == .choose(hasKeyring: false))
        h.flow.chooseRestore()
        await h.flow.restore(recoveryText: RecoveryKey.generate().displayText)
        h.flow.startNewJournalInstead()
        #expect(h.flow.step == .choose(hasKeyring: false))
        #expect(await h.flow.createNewJournal() != nil)
    }

    @Test func recoveryFromLockNeverCreatesJournal() async throws {
        let h = make(start: .restore, allowsNewJournal: false) { _, vault, config in
            config.serverURL = URL(string: "https://journal.example.com")
            config.immichURL = URL(string: "https://photos.example.com")
            try? vault.store("token-1", for: .deviceToken)
            try? vault.store("immich-key", for: .immichAPIKey)
        }
        defer { h.cleanUp() }
        // The lock screen's recovery flow has its own Cancel: no Back and no keyring-reset hint.
        #expect(!h.flow.canGoBack)
        #expect(!h.flow.canReturnToChoose)
        await h.flow.restore(recoveryText: RecoveryKey.generate().displayText)
        #expect(h.flow.errorMessage == SetupFlow.noJournalOnLockMessage)
        #expect(!h.flow.offersNewJournal)
        h.flow.startNewJournalInstead()
        #expect(h.flow.step == .restore)
        #expect(await h.flow.createNewJournal() == nil)
        #expect(h.server.uploads.isEmpty)
        #expect(!h.vault.hasJournalKey())
    }

    @Test func vaultErrorMessage() async throws {
        let (keyring, recovery, _) = try existingKeyring()
        let h = make { server, _, _ in server.keyringOnServer = keyring }
        defer { h.cleanUp() }
        await reachChoose(h)
        h.flow.chooseRestore()
        h.vault.failStore = true
        await h.flow.restore(recoveryText: recovery.displayText)
        #expect(h.flow.errorMessage == "Could not save the key on this iPhone. Turn on a passcode and Face ID.")
        #expect(h.flow.step == .restore)
    }

    @Test func resumeUsesStoredServer() async throws {
        let h = make { server, vault, config in
            config.serverURL = URL(string: "https://journal.example.com")
            try? vault.store("saved-token", for: .deviceToken)
            server.pairError = OpenJournalAPIError.invalidInvite
        }
        defer { h.cleanUp() }
        await h.flow.connectServer(url: serverURL, inviteCode: "USED", deviceName: "d")
        #expect(h.flow.step == .immich)
        #expect(h.flow.errorMessage == nil)
    }

    @Test func revokedTokenPairsAgain() async throws {
        let h = make { server, vault, config in
            config.serverURL = URL(string: "https://journal.example.com")
            try? vault.store("revoked-token", for: .deviceToken)
            server.keyringError = OpenJournalAPIError.unauthorized
        }
        defer { h.cleanUp() }
        await h.flow.connectServer(url: serverURL, inviteCode: "OLD", deviceName: "d")
        #expect(h.flow.step == .server)
        #expect(h.flow.errorMessage == "This iPhone is no longer paired. Enter a new invite code.")
        #expect(try h.vault.secret(.deviceToken) != "revoked-token")
        h.server.keyringError = nil
        await h.flow.connectServer(url: serverURL, inviteCode: "NEW", deviceName: "d")
        #expect(h.flow.step == .immich)
        #expect(try h.vault.secret(.deviceToken) == "token-1")
    }

    @Test func restoreClearsPendingSecrets() async throws {
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        h.server.loseResponse = true
        _ = await h.flow.createNewJournal()
        h.flow.chooseRestore()
        // Kept for a create that continues, but not shown outside the recovery-key screen.
        #expect(h.flow.holdsPendingJournal)
        #expect(h.flow.pendingRecoveryKey == nil)
        let (keyring, recovery, _) = try existingKeyring()
        h.server.keyringOnServer = keyring
        await h.flow.restore(recoveryText: recovery.displayText)
        #expect(h.flow.step == .done)
        #expect(!h.flow.holdsPendingJournal)
        #expect(h.flow.pendingRecoveryKey == nil)
    }

    @Test func chooseRestoreKeepsPending() async throws {
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        // The upload lands, but its answer is lost.
        h.server.loseResponse = true
        #expect(await h.flow.createNewJournal() == nil)
        h.server.loseResponse = false
        // The user looks at the restore screen and goes back.
        h.flow.chooseRestore()
        #expect(h.flow.holdsPendingJournal)
        h.flow.back()
        #expect(h.flow.step == .choose(hasKeyring: false))
        #expect(h.flow.holdsPendingJournal)
        // The retry finds its own keyring on the server and shows the recovery key that opens it.
        let recovery = await h.flow.createNewJournal()
        #expect(recovery != nil)
        #expect(h.flow.step == .showRecoveryKey)
        #expect(h.server.uploads.count == 1)
        let unwrapped = try h.server.uploads[0].unwrap(with: try #require(recovery))
        h.flow.confirmRecoveryKeySaved()
        #expect(!h.flow.holdsPendingJournal)
        let stored = try await h.vault.journalKey(reason: "test")
        #expect(unwrapped.rawRepresentation == stored.rawRepresentation)
    }

    @Test func restoreAtLaunchCanGoBack() async throws {
        // Setup stopped on the recovery-key screen after the keyring upload. The app starts again at the restore step.
        let (keyring, _, _) = try existingKeyring()
        let h = make(start: .restore) { server, vault, config in
            server.keyringOnServer = keyring
            config.serverURL = URL(string: "https://journal.example.com")
            config.immichURL = URL(string: "https://photos.example.com")
            try? vault.store("saved-token", for: .deviceToken)
            try? vault.store("immich-key", for: .immichAPIKey)
        }
        defer { h.cleanUp() }
        #expect(h.flow.step == .restore)
        #expect(!h.flow.canGoBack)
        #expect(h.flow.canReturnToChoose)
        #expect(SetupFlow.keyringResetHint
            == "Made a new journal and never saved its key? While it is still empty, run `openjournal keyring-reset` on the server.")
        // A failed read of the keyring stays on the restore step.
        h.server.keyringError = URLError(.notConnectedToInternet)
        await h.flow.returnToChoose()
        #expect(h.flow.step == .restore)
        #expect(h.flow.errorMessage == SetupFlow.serverMessage)
        // Back reads the keyring and shows the choice.
        h.server.keyringError = nil
        await h.flow.returnToChoose()
        #expect(h.flow.step == .choose(hasKeyring: true))
        #expect(h.flow.errorMessage == nil)
        #expect(h.server.lastToken == "saved-token")
        // From the choice, the restore step has the normal Back.
        h.flow.chooseRestore()
        #expect(h.flow.canGoBack)
        #expect(!h.flow.canReturnToChoose)
        h.flow.back()
        #expect(h.flow.step == .choose(hasKeyring: true))
        // After `openjournal keyring-reset`, Back from a launch restore step offers a new journal.
        let again = make(start: .restore) { _, vault, config in
            config.serverURL = URL(string: "https://journal.example.com")
            config.immichURL = URL(string: "https://photos.example.com")
            try? vault.store("saved-token", for: .deviceToken)
            try? vault.store("immich-key", for: .immichAPIKey)
        }
        defer { again.cleanUp() }
        await again.flow.returnToChoose()
        #expect(again.flow.step == .choose(hasKeyring: false))
        #expect(await again.flow.createNewJournal() != nil)
    }

    @Test func restoreUnauthorizedMessage() async throws {
        let h = make(start: .restore) { server, vault, config in
            config.serverURL = URL(string: "https://journal.example.com")
            config.immichURL = URL(string: "https://photos.example.com")
            try? vault.store("revoked-token", for: .deviceToken)
            try? vault.store("immich-key", for: .immichAPIKey)
            server.keyringError = OpenJournalAPIError.unauthorized
        }
        defer { h.cleanUp() }
        await h.flow.restore(recoveryText: RecoveryKey.generate().displayText)
        #expect(h.flow.step == .restore)
        #expect(h.flow.errorMessage
            == "This iPhone is no longer paired with the server. Your entries are safe on this iPhone.")
        await h.flow.returnToChoose()
        #expect(h.flow.step == .restore)
        #expect(h.flow.errorMessage == SetupFlow.unpairedMessage)
        // A transport error keeps the server message.
        h.server.keyringError = URLError(.timedOut)
        await h.flow.restore(recoveryText: RecoveryKey.generate().displayText)
        #expect(h.flow.errorMessage == SetupFlow.serverMessage)
    }

    @Test func newJournalRefusedOverLocalEntries() async throws {
        // A setup that must not make a new journal (this iPhone holds entries) reaches an empty server.
        let h = make(allowsNewJournal: false)
        defer { h.cleanUp() }
        await reachChoose(h)
        #expect(h.flow.step == .choose(hasKeyring: false))
        #expect(await h.flow.createNewJournal() == nil)
        #expect(h.flow.errorMessage == SetupFlow.noJournalOnLockMessage)
        #expect(h.server.uploads.isEmpty)
        #expect(!h.flow.holdsPendingJournal)
    }

    @Test func urlWithCredentialsRefused() async throws {
        let h = make()
        defer { h.cleanUp() }
        await h.flow.connectServer(url: URL(string: "https://user:pw@journal.example.com")!, inviteCode: "X", deviceName: "d")
        #expect(h.flow.step == .server)
        #expect(h.flow.errorMessage == "Use an https:// address.")
    }

    @Test(arguments: ["2.5.0", "5.0.0"]) func immichNeedsVersion3Or4(version: String) async throws {
        let h = make(immich: FakeImmich(version: version))
        defer { h.cleanUp() }
        await h.flow.connectServer(url: serverURL, inviteCode: "ABCD-1234", deviceName: "Test iPhone")
        await h.flow.connectImmich(url: immichURL, apiKey: "immich-key")
        #expect(h.flow.step == .immich)
        #expect(h.flow.errorMessage == "This Immich version is not supported. OpenJournal needs Immich 3 or 4.")
        #expect(try h.vault.secret(.immichAPIKey) == nil)
    }

    @Test func immich4Accepted() async throws {
        let h = make(immich: FakeImmich(version: "4.0.0"))
        defer { h.cleanUp() }
        await h.flow.connectServer(url: serverURL, inviteCode: "ABCD-1234", deviceName: "Test iPhone")
        await h.flow.connectImmich(url: immichURL, apiKey: "immich-key")
        #expect(h.flow.errorMessage == nil)
        #expect(h.flow.step == .choose(hasKeyring: false))
        #expect(try h.vault.secret(.immichAPIKey) == "immich-key")
    }

    @Test func immichVersionGate() {
        for accepted in ["3.0.1", "3.4.3", "4.0.0", "4.12.1"] { #expect(SetupFlow.isSupportedImmich(accepted)) }
        for refused in ["2.5.0", "1.0.0", "5.0.0", "30.0.0", "", "v3.0.0", "three"] {
            #expect(!SetupFlow.isSupportedImmich(refused))
        }
    }

    @Test func immichKeyRefused() async throws {
        let h = make(immich: FakeImmich(accessError: ImmichError.unauthorized))
        defer { h.cleanUp() }
        await h.flow.connectServer(url: serverURL, inviteCode: "ABCD-1234", deviceName: "Test iPhone")
        await h.flow.connectImmich(url: immichURL, apiKey: "immich-key")
        #expect(h.flow.step == .immich)
        #expect(h.flow.errorMessage == "Immich refused the key. Check that it has asset.read and asset.view.")
        #expect(try h.vault.secret(.immichAPIKey) == nil)
    }

    @Test func invalidInviteMessage() async throws {
        let h = make()
        defer { h.cleanUp() }
        h.server.pairError = OpenJournalAPIError.invalidInvite
        await h.flow.connectServer(url: serverURL, inviteCode: "WRONG", deviceName: "Test iPhone")
        #expect(h.flow.step == .server)
        #expect(h.flow.errorMessage == "This invite code is not valid or has expired.")
        #expect(try h.vault.secret(.deviceToken) == nil)
        h.server.pairError = OpenJournalAPIError.pairingLocked
        await h.flow.connectServer(url: serverURL, inviteCode: "WRONG", deviceName: "Test iPhone")
        #expect(h.flow.errorMessage == "Too many wrong codes. Make a new invite on the server.")
        h.server.pairError = URLError(.notConnectedToInternet)
        await h.flow.connectServer(url: serverURL, inviteCode: "WRONG", deviceName: "Test iPhone")
        #expect(h.flow.errorMessage == "Could not reach the server.")
    }

    @Test func httpServerRefused() async throws {
        let h = make()
        defer { h.cleanUp() }
        await h.flow.connectServer(url: URL(string: "http://journal.example.com")!, inviteCode: "X", deviceName: "d")
        #expect(h.flow.step == .server)
        #expect(h.flow.errorMessage == "Use an https:// address.")
        await h.flow.connectServer(url: URL(string: "http://localhost:8080")!, inviteCode: "X", deviceName: "d")
        #expect(h.flow.step == .immich)
        #expect(h.flow.errorMessage == nil)
    }

    @Test func restoreWithoutKeyring() async throws {
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        h.flow.chooseRestore()
        await h.flow.restore(recoveryText: RecoveryKey.generate().displayText)
        #expect(h.flow.errorMessage == "This server has no journal yet.")
        #expect(h.flow.step == .restore)
    }

    @Test func startsAtRestoreWhenPaired() async throws {
        let (keyring, recovery, key) = try existingKeyring()
        let h = make(start: .restore) { server, vault, config in
            server.keyringOnServer = keyring
            config.serverURL = URL(string: "https://journal.example.com")
            try? vault.store("saved-token", for: .deviceToken)
        }
        defer { h.cleanUp() }
        #expect(h.flow.step == .restore)
        await h.flow.restore(recoveryText: recovery.displayText)
        #expect(h.flow.step == .done)
        #expect(h.server.lastToken == "saved-token")
        let stored = try await h.vault.journalKey(reason: "test")
        #expect(stored.rawRepresentation == key.rawRepresentation)
    }

    // MARK: Home addresses

    @Test func provenHomeAddressesUsedAfterPairing() async throws {
        let h = make()
        defer { h.cleanUp() }
        #expect(h.flow.storedServerHomeURL == nil)
        await h.flow.connectServer(url: serverURL, homeURL: serverHome, inviteCode: "ABCD-1234", deviceName: "Test iPhone")
        #expect(h.flow.step == .immich)
        #expect(h.flow.errorMessage == nil)
        // Pairing has no token to prove the home address with: it uses the away address. The keyring read then
        // goes home, after a proof made with the new token.
        #expect(h.server.urls == [serverURL, serverHome])
        #expect(h.proofs.pairs == ["device-1/token-1"])
        #expect(h.config.serverURL == serverURL)
        #expect(h.config.serverHomeURL == serverHome)
        #expect(h.flow.storedServerHomeURL == serverHome)

        await h.flow.connectImmich(url: immichURL, homeURL: immichHome, apiKey: "immich-key")
        #expect(h.flow.step == .choose(hasKeyring: false))
        #expect(!h.immichURLs.urls.isEmpty)
        #expect(h.immichURLs.urls.allSatisfy { $0 == immichHome })
        #expect(h.config.immichURL == immichURL)
        #expect(h.config.immichHomeURL == immichHome)
        #expect(h.probes.urls == [serverHome, immichHome])

        // The rest of setup uses the home address too.
        #expect(await h.flow.createNewJournal() != nil)
        #expect(h.server.urls.last == serverHome)
        #expect(h.server.uploads.count == 1)
    }

    @Test func immichOnAnotherHostUsesAway() async throws {
        let h = make()
        defer { h.cleanUp() }
        await h.flow.connectServer(url: serverURL, homeURL: serverHome, inviteCode: "ABCD-1234", deviceName: "Test iPhone")
        let otherHost = URL(string: "http://photos.local:2283")!
        await h.flow.connectImmich(url: immichURL, homeURL: otherHost, apiKey: "immich-key")
        #expect(h.flow.step == .choose(hasKeyring: false))
        #expect(h.immichURLs.urls.allSatisfy { $0 == immichURL })
        #expect(!h.probes.urls.contains(otherHost))
        // Kept: the Addresses sheet explains why it is not used.
        #expect(h.config.immichHomeURL == otherHost)
    }

    @Test func unprovenHomeUsesAway() async throws {
        let h = make(homeAnswers: false)
        defer { h.cleanUp() }
        await h.flow.connectServer(url: serverURL, homeURL: serverHome, inviteCode: "ABCD-1234", deviceName: "Test iPhone")
        #expect(h.flow.step == .immich)
        #expect(h.server.urls == [serverURL, serverURL])
        // Kept: the app uses it when it proves itself.
        #expect(h.config.serverHomeURL == serverHome)
        await h.flow.connectImmich(url: immichURL, homeURL: immichHome, apiKey: "immich-key")
        #expect(h.flow.step == .choose(hasKeyring: false))
        // The server is not proven, so Immich is not even asked at home.
        #expect(h.immichURLs.urls.allSatisfy { $0 == immichURL })
        #expect(!h.probes.urls.contains(immichHome))
        #expect(h.config.immichHomeURL == immichHome)
    }

    @Test func homeFailureAfterProofRetriesOnAway() async throws {
        let h = make()
        defer { h.cleanUp() }
        // The proof passed, but the keyring request on the home address fails in transport.
        h.server.down = [serverHome]
        await h.flow.connectServer(url: serverURL, homeURL: serverHome, inviteCode: "ABCD-1234", deviceName: "Test iPhone")
        #expect(h.flow.step == .immich)
        #expect(h.server.urls == [serverURL, serverHome, serverURL])
        #expect(try h.vault.secret(.deviceToken) == "token-1")
    }

    @Test func homeAddressMustBeLocal() async throws {
        let h = make()
        defer { h.cleanUp() }
        await h.flow.connectServer(
            url: serverURL, homeURL: URL(string: "http://journal.example.com")!, inviteCode: "X", deviceName: "d")
        #expect(h.flow.step == .server)
        #expect(h.flow.errorMessage == "Use a home address on your local network (for example a .local name).")
        #expect(h.server.urls.isEmpty)
        #expect(try h.vault.secret(.deviceToken) == nil)
        #expect(h.config.serverHomeURL == nil)
        // Text with no scheme, and text that is not an address at all.
        h.flow.rejectHomeAddress(.needsScheme)
        #expect(h.flow.errorMessage == "Start the address with http://")
        h.flow.rejectHomeAddress(.notLocal)
        #expect(h.flow.errorMessage == HomeAddress.refusedMessage)
        await h.flow.connectServer(
            url: serverURL, homeURL: URL(string: "ftp://journal.local")!, inviteCode: "X", deviceName: "d")
        #expect(h.flow.errorMessage == "Start the address with http://")

        await h.flow.connectServer(url: serverURL, homeURL: URL(string: "http://192.168.1.20:8097")!, inviteCode: "X", deviceName: "d")
        #expect(h.flow.step == .immich)
        await h.flow.connectImmich(url: immichURL, homeURL: URL(string: "http://photos.example.com")!, apiKey: "immich-key")
        #expect(h.flow.step == .immich)
        #expect(h.flow.errorMessage == HomeAddress.refusedMessage)
        #expect(h.immichURLs.urls.isEmpty)
        #expect(try h.vault.secret(.immichAPIKey) == nil)
        #expect(h.config.immichHomeURL == nil)
    }

    /// The iPhone moves to another network within five minutes of the proof: setup proves home again before it sends
    /// the Immich key or the token there.
    @Test func networkChangeAfterTheProofProvesAgain() async throws {
        let h = make()
        defer { h.cleanUp() }
        await h.flow.connectServer(url: serverURL, homeURL: serverHome, inviteCode: "ABCD-1234", deviceName: "d")
        #expect(h.server.urls == [serverURL, serverHome])
        h.network.advance()
        h.homeAnswers.value = false
        await h.flow.connectImmich(url: immichURL, homeURL: immichHome, apiKey: "immich-key")
        #expect(h.flow.step == .choose(hasKeyring: false))
        #expect(!h.immichURLs.urls.isEmpty)
        #expect(h.immichURLs.urls.allSatisfy { $0 == immichURL })
        #expect(h.probes.urls == [serverHome, serverHome])
        #expect(await h.flow.createNewJournal() != nil)
        #expect(h.server.urls.last == serverURL)
    }

    @Test func homeAddressIsStoredLowercase() async throws {
        let h = make()
        defer { h.cleanUp() }
        await h.flow.connectServer(
            url: serverURL, homeURL: URL(string: "HTTP://Journal.LOCAL.:8097")!, inviteCode: "ABCD-1234", deviceName: "d")
        #expect(h.flow.step == .immich)
        #expect(h.config.serverHomeURL == serverHome)
        #expect(h.server.urls == [serverURL, serverHome])
    }

    @Test func noHomeAddressNeverProbes() async throws {
        let h = make()
        defer { h.cleanUp() }
        await reachChoose(h)
        #expect(h.flow.step == .choose(hasKeyring: false))
        #expect(h.probes.urls.isEmpty)
        #expect(h.server.urls.allSatisfy { $0 == serverURL })
        #expect(h.config.serverHomeURL == nil)
        #expect(h.config.immichHomeURL == nil)
    }
}
