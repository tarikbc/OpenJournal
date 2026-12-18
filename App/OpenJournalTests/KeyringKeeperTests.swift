import Foundation
import Testing
import OpenJournalCore
@testable import OpenJournal

/// The OpenJournal server's keyring and pairing, for the keyring and Pair again tests: what it holds, each call, and
/// the address and token of each call. It refuses a second keyring as the real server does
/// (`OpenJournalAPIError.exists`), and it can be offline.
final class FakeKeyringServer: @unchecked Sendable {
    struct Call: Equatable {
        let url: URL
        let token: String?
    }

    struct Pairing: Equatable {
        let call: Call
        let code: String
        let deviceName: String
    }

    private let lock = NSLock()
    private var _keyring: Keyring?
    private var _arrivesBeforeUpload: Keyring?
    private var _reads: [Call] = []
    private var _creates: [Keyring] = []
    private var _pairings: [Pairing] = []
    private var _offline = false
    private var _pairError: Error?
    private var _readGate: TestGate?
    private var _heldReads = 0

    /// The keyring the server holds.
    var keyringOnServer: Keyring? {
        get { lock.withLock { _keyring } }
        set { lock.withLock { _keyring = newValue } }
    }
    /// Another device's keyring that the server takes just before the next upload is decided.
    var arrivesBeforeUpload: Keyring? {
        get { lock.withLock { _arrivesBeforeUpload } }
        set { lock.withLock { _arrivesBeforeUpload = newValue } }
    }
    /// Every call fails in transport.
    var offline: Bool {
        get { lock.withLock { _offline } }
        set { lock.withLock { _offline = newValue } }
    }
    /// `pair` throws this error.
    var pairError: Error? {
        get { lock.withLock { _pairError } }
        set { lock.withLock { _pairError = newValue } }
    }
    /// Each keyring read waits for this gate before it answers. A cancel does not stop the wait: the answer may
    /// already be on its way.
    var readGate: TestGate? {
        get { lock.withLock { _readGate } }
        set { lock.withLock { _readGate = newValue } }
    }
    /// The keyring reads that reached `readGate`.
    var heldReads: Int { lock.withLock { _heldReads } }
    /// The keyring reads, in order.
    var reads: [Call] { lock.withLock { _reads } }
    /// The keyrings the server took.
    var creates: [Keyring] { lock.withLock { _creates } }
    var pairings: [Pairing] { lock.withLock { _pairings } }

    /// What `pair` answers.
    static let pairResult = try! JSONDecoder().decode(
        PairResult.self, from: Data(#"{"deviceId":"device-2","token":"new-token"}"#.utf8))

    /// The server as reached at `url` with `token`.
    func at(_ url: URL, token: String?) -> any SetupServer { Reached(call: Call(url: url, token: token), server: self) }

    private func pair(_ call: Call, code: String, deviceName: String) throws -> PairResult {
        try lock.withLock {
            if _offline { throw URLError(.notConnectedToInternet) }
            if let _pairError { throw _pairError }
            _pairings.append(Pairing(call: call, code: code, deviceName: deviceName))
            return Self.pairResult
        }
    }

    private func waitAtReadGate() async {
        let gate: TestGate? = lock.withLock {
            if _readGate != nil { _heldReads += 1 }
            return _readGate
        }
        await gate?.wait()
    }

    private func keyring(_ call: Call) throws -> Keyring? {
        try lock.withLock {
            if _offline { throw URLError(.notConnectedToInternet) }
            _reads.append(call)
            return _keyring
        }
    }

    private func createKeyring(_ keyring: Keyring) throws {
        try lock.withLock {
            if _offline { throw URLError(.notConnectedToInternet) }
            if let other = _arrivesBeforeUpload {
                _keyring = other
                _arrivesBeforeUpload = nil
            }
            if _keyring != nil { throw OpenJournalAPIError.exists }
            _creates.append(keyring)
            _keyring = keyring
        }
    }

    private struct Reached: SetupServer {
        let call: Call
        let server: FakeKeyringServer
        func pair(code: String, deviceName: String) async throws -> PairResult {
            try server.pair(call, code: code, deviceName: deviceName)
        }
        func keyring() async throws -> Keyring? {
            await server.waitAtReadGate()
            return try server.keyring(call)
        }
        func createKeyring(_ keyring: Keyring) async throws { try server.createKeyring(keyring) }
    }
}

/// The keyring copy, putting it back, and Settings › Check recovery key (`KeyringKeeper`).
@MainActor
struct KeyringKeeperTests {
    /// This journal: its key, its recovery key and its keyring (K).
    private let journalKey: JournalKey
    private let recovery: RecoveryKey
    private let keyring: Keyring
    /// Another journal: its recovery key and its keyring (K2).
    private let otherRecovery: RecoveryKey
    private let otherKeyring: Keyring

    init() throws {
        journalKey = .generate()
        recovery = .generate()
        keyring = try Keyring.wrap(journalKey, with: recovery)
        otherRecovery = .generate()
        otherKeyring = try Keyring.wrap(.generate(), with: otherRecovery)
    }

    /// A keeper on a fake server, with its own UserDefaults.
    private struct Rig {
        let server = FakeKeyringServer()
        let suite = "KeyringKeeperTests-\(UUID().uuidString)"
        let defaults: UserDefaults
        let config: AppConfig
        let keeper: KeyringKeeper

        @MainActor init(cached: Keyring? = nil, onServer: Keyring? = nil) {
            defaults = UserDefaults(suiteName: suite)!
            var config = AppConfig(defaults: defaults)
            config.cachedKeyring = cached
            self.config = config
            server.keyringOnServer = onServer
            let server = server
            let away = URL(string: "https://journal.example.test")!
            keeper = KeyringKeeper(config: config) {
                FailoverEndpoint(selector: EndpointSelector(away: away, home: nil, probe: { _ in false })) {
                    server.at($0, token: "token")
                }
            }
        }

        func cleanUp() { UserDefaults().removePersistentDomain(forName: suite) }
    }

    /// `text` with one symbol changed: the checksum catches it.
    private func typo(_ text: String) -> String {
        var characters = Array(text)
        let index = characters.firstIndex { $0 != "-" }!
        characters[index] = characters[index] == "A" ? "B" : "A"
        return String(characters)
    }

    // MARK: Keeping the keyring on the server

    @Test func firstReadTrustsServerKeyring() async {
        let rig = Rig(onServer: keyring)
        defer { rig.cleanUp() }
        #expect(rig.keeper.status == .unknown)
        await rig.keeper.ensureOnServer()
        #expect(rig.keeper.status == .onServer)
        #expect(rig.config.cachedKeyring == keyring)
        #expect(rig.server.creates.isEmpty)
    }

    @Test func restoredServerGetsKeyringBack() async {
        let rig = Rig(cached: keyring)
        defer { rig.cleanUp() }
        await rig.keeper.ensureOnServer()
        #expect(rig.server.creates == [keyring])
        #expect(rig.keeper.status == .putBack)
        #expect(rig.server.keyringOnServer == keyring)
        // The next check finds it there and uploads nothing more.
        await rig.keeper.ensureOnServer()
        #expect(rig.server.creates == [keyring])
        #expect(rig.keeper.status == .onServer)
    }

    @Test func otherJournalKeyringIsReported() async {
        let rig = Rig(cached: keyring, onServer: otherKeyring)
        defer { rig.cleanUp() }
        await rig.keeper.ensureOnServer()
        #expect(rig.keeper.status == .otherJournal)
        #expect(rig.config.cachedKeyring == keyring)
        #expect(rig.server.creates.isEmpty)
        #expect(rig.server.keyringOnServer == otherKeyring)
    }

    @Test func putBackRefusedComparesWithTheServer() async {
        // Another device puts its keyring on the server between the read and the upload: the server refuses the
        // upload, and the keeper compares with what the server has now.
        let rig = Rig(cached: keyring)
        defer { rig.cleanUp() }
        rig.server.arrivesBeforeUpload = otherKeyring
        await rig.keeper.ensureOnServer()
        #expect(rig.keeper.status == .otherJournal)
        #expect(rig.server.creates.isEmpty)
        #expect(rig.server.keyringOnServer == otherKeyring)
        #expect(rig.config.cachedKeyring == keyring)
    }

    @Test func missingKeyringWithoutCopy() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        await rig.keeper.ensureOnServer()
        #expect(rig.keeper.status == .missing)
        #expect(rig.server.creates.isEmpty)
        #expect(rig.config.cachedKeyring == nil)
    }

    @Test func offlineKeepsStatus() async {
        let rig = Rig(onServer: keyring)
        defer { rig.cleanUp() }
        rig.server.offline = true
        await rig.keeper.ensureOnServer()
        #expect(rig.keeper.status == .unknown)
        #expect(rig.config.cachedKeyring == nil)
        rig.server.offline = false
        await rig.keeper.ensureOnServer()
        #expect(rig.keeper.status == .onServer)
        rig.server.keyringOnServer = nil
        rig.server.offline = true
        await rig.keeper.ensureOnServer()
        #expect(rig.keeper.status == .onServer)
        #expect(rig.server.creates.isEmpty)
    }

    // MARK: Check recovery key

    @Test func checkRecoveryKeyOpens() async {
        let rig = Rig(onServer: keyring)
        defer { rig.cleanUp() }
        #expect(await rig.keeper.check(recoveryText: recovery.displayText, journalKey: journalKey) == .opens)
        #expect(rig.config.cachedKeyring == keyring)
        #expect(rig.keeper.status == .onServer)
        // Typed in lower case, with spaces for the dashes.
        let typed = recovery.displayText.lowercased().replacingOccurrences(of: "-", with: " ")
        #expect(await rig.keeper.check(recoveryText: typed, journalKey: journalKey) == .opens)
        #expect(rig.server.creates.isEmpty)
    }

    @Test func checkRecoveryKeyMistakes() async {
        let rig = Rig(onServer: keyring)
        defer { rig.cleanUp() }
        #expect(await rig.keeper.check(recoveryText: otherRecovery.displayText, journalKey: journalKey) == .wrongKey)
        #expect(await rig.keeper.check(recoveryText: typo(recovery.displayText), journalKey: journalKey) == .typo)
        #expect(await rig.keeper.check(recoveryText: "hello", journalKey: journalKey) == .notAKey)
        #expect(rig.server.creates.isEmpty)
        #expect(rig.config.cachedKeyring == nil)
    }

    @Test func checkPutsKeyringBackWhenMissing() async throws {
        let rig = Rig()
        defer { rig.cleanUp() }
        let typed = recovery.displayText
        // No keyring anywhere: the key becomes the way back only once it is typed twice.
        #expect(await rig.keeper.check(recoveryText: typed, journalKey: journalKey) == .typeAgain)
        #expect(rig.server.creates.isEmpty)
        #expect(rig.keeper.status == .missing)
        #expect(await rig.keeper.check(recoveryText: typed, again: typed, journalKey: journalKey) == .putBack)
        #expect(rig.server.creates.count == 1)
        let created = try #require(rig.server.creates.first)
        let opened = try created.unwrap(with: recovery)
        #expect(opened.rawRepresentation == journalKey.rawRepresentation)
        #expect(opened.keyVersion == journalKey.keyVersion)
        #expect(rig.config.cachedKeyring == created)
        #expect(rig.keeper.status == .putBack)
    }

    @Test func checkPutsCopyBack() async {
        // The server lost its keyring and this iPhone has the copy: the right key puts back that copy, not a new one.
        // The copy exists, so the key is typed once.
        let single = Rig(cached: keyring)
        defer { single.cleanUp() }
        let typed = recovery.displayText
        #expect(await single.keeper.check(recoveryText: typed, journalKey: journalKey) == .putBack)
        #expect(single.server.creates == [keyring])
        #expect(single.keeper.status == .putBack)
        // Typed twice: the same copy goes back.
        let rig = Rig(cached: keyring)
        defer { rig.cleanUp() }
        #expect(await rig.keeper.check(recoveryText: typed, again: typed, journalKey: journalKey) == .putBack)
        #expect(rig.server.creates == [keyring])
        #expect(rig.keeper.status == .putBack)
    }

    @Test func checkOpensCopyWhileServerHoldsAnotherJournal() async {
        // The key opens this iPhone's copy, but the server holds another journal's keyring: the Settings row says so.
        let rig = Rig(cached: keyring, onServer: otherKeyring)
        defer { rig.cleanUp() }
        #expect(await rig.keeper.check(recoveryText: recovery.displayText, journalKey: journalKey) == .opens)
        #expect(rig.keeper.status == .otherJournal)
        #expect(rig.config.cachedKeyring == keyring)
        #expect(rig.server.keyringOnServer == otherKeyring)
        #expect(rig.server.creates.isEmpty)
    }

    @Test func checkUsesCopyWhenOffline() async {
        let rig = Rig(cached: keyring)
        defer { rig.cleanUp() }
        rig.server.offline = true
        #expect(await rig.keeper.check(recoveryText: recovery.displayText, journalKey: journalKey) == .opens)
        #expect(await rig.keeper.check(recoveryText: otherRecovery.displayText, journalKey: journalKey) == .wrongKey)
        let bare = Rig()
        defer { bare.cleanUp() }
        bare.server.offline = true
        #expect(await bare.keeper.check(recoveryText: recovery.displayText, journalKey: journalKey) == .offline)
        #expect(rig.server.creates.isEmpty && bare.server.creates.isEmpty)
    }

    // MARK: Never lock the journal to a wrong key

    @Test func newKeyringNeedsTwoMatchingKeys() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        let typed = recovery.displayText
        #expect(
            await rig.keeper.check(recoveryText: typed, again: otherRecovery.displayText, journalKey: journalKey)
                == .keysDiffer)
        #expect(await rig.keeper.check(recoveryText: typed, again: typo(typed), journalKey: journalKey) == .keysDiffer)
        #expect(await rig.keeper.check(recoveryText: typed, again: "", journalKey: journalKey) == .keysDiffer)
        #expect(rig.server.creates.isEmpty)
        #expect(rig.config.cachedKeyring == nil)
        #expect(RecoveryCheckCopy.text(.keysDiffer) == "The two keys are not the same.")
    }

    @Test func keyThatDoesNotOpenTheKeyringUploadsNothing() async {
        // Typed twice the same: only the keyring that exists can stop an upload.
        let typed = otherRecovery.displayText
        let onServer = Rig(onServer: keyring)
        let copy = Rig(cached: keyring)
        let offline = Rig(cached: keyring)
        offline.server.offline = true
        // A copy that the typed key opens, to another journal's key.
        let foreign = Rig(cached: otherKeyring)
        let rigs = [onServer, copy, offline, foreign]
        defer { rigs.forEach { $0.cleanUp() } }
        for rig in rigs {
            #expect(await rig.keeper.check(recoveryText: typed, again: typed, journalKey: journalKey) == .wrongKey)
            #expect(rig.server.creates.isEmpty)
        }
        #expect(onServer.server.keyringOnServer == keyring)
        #expect(copy.server.keyringOnServer == nil && foreign.server.keyringOnServer == nil)
        #expect(copy.config.cachedKeyring == keyring && foreign.config.cachedKeyring == otherKeyring)
    }

    @Test func checkKeepsNoCopyOfTheKey() async {
        let rig = Rig()
        defer { rig.cleanUp() }
        let typed = recovery.displayText
        let wrong = otherRecovery.displayText
        _ = await rig.keeper.check(recoveryText: typed, journalKey: journalKey)
        _ = await rig.keeper.check(recoveryText: typed, again: typed, journalKey: journalKey)
        _ = await rig.keeper.check(recoveryText: wrong, again: wrong, journalKey: journalKey)
        #expect(rig.keeper.status == .putBack)
        // Nothing the keeper holds is a typed text, a recovery key or the journal key.
        let secrets = [recovery.rawRepresentation, otherRecovery.rawRepresentation, journalKey.rawRepresentation]
        #expect(!Self.holdsSecret(rig.keeper, texts: [typed, wrong], bytes: secrets))
        // UserDefaults hold only the keyring the server has.
        let stored = rig.defaults.persistentDomain(forName: rig.suite) ?? [:]
        #expect(Array(stored.keys) == ["oj.keyring"])
        #expect(!Self.holdsSecret(stored, texts: [typed, wrong], bytes: secrets))
        #expect(rig.config.cachedKeyring == rig.server.keyringOnServer)
    }

    @Test func checkCopy() {
        #expect(RecoveryCheckCopy.text(.opens) == "This recovery key opens your journal.")
        #expect(
            RecoveryCheckCopy.text(.putBack)
                == "The server had no journal key. OpenJournal put it back, locked with this recovery key.")
        #expect(RecoveryCheckCopy.text(.wrongKey) == "This recovery key does not open this journal.")
        #expect(RecoveryCheckCopy.text(.typo) == "There is a typo in the recovery key.")
        #expect(RecoveryCheckCopy.text(.notAKey) == "This is not a recovery key.")
        #expect(RecoveryCheckCopy.text(.offline) == "Could not reach the server.")
        #expect(
            RecoveryCheckCopy.text(.typeAgain)
                == "The server has no journal key. The key you type becomes the way back into this journal. "
                + "Type it again to put it back.")
        #expect(
            RecoveryCheckCopy.statusNote(.missing)
                == "The server has no journal key. Check your recovery key to put it back.")
        #expect(
            RecoveryCheckCopy.statusNote(.otherJournal) == "The server holds another journal's key. Check the server.")
        for status in [KeyringKeeper.Status.unknown, .onServer, .putBack] {
            #expect(RecoveryCheckCopy.statusNote(status) == nil)
        }
    }

    /// True when `value`, or anything it holds (followed down its stored properties), is a `RecoveryKey` or a
    /// `JournalKey`, a text that contains one of `texts`, or data that contains one of `bytes`.
    static func holdsSecret(_ value: Any, texts: [String], bytes: [Data], depth: Int = 0) -> Bool {
        guard depth < 10 else { return false }
        if value is RecoveryKey || value is JournalKey { return true }
        if let text = value as? String, texts.contains(where: { text.contains($0) }) { return true }
        if let data = value as? Data, bytes.contains(where: { data.range(of: $0) != nil }) { return true }
        return Mirror(reflecting: value).children.contains {
            holdsSecret($0.value, texts: texts, bytes: bytes, depth: depth + 1)
        }
    }
}
