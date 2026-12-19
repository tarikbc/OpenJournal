import Foundation
import Testing
import OpenJournalCore
@testable import OpenJournal

/// Settings › Pair again (`RepairModel`, `AppModel.replacePairing`), the keyring checks after a sync, and a lock during
/// Settings › Check recovery key.
@MainActor
struct RepairTests {
    /// The tokens the app made its sync clients with, in order.
    private final class Tokens: @unchecked Sendable {
        private let lock = NSLock()
        private var _list: [String] = []
        var list: [String] { lock.withLock { _list } }
        func append(_ token: String) { lock.withLock { _list.append(token) } }
    }

    /// A set-up app whose sync reaches `journal` with `accepted` and `refused` with any other token; pairing and the
    /// keyring go to `server`. The stored token is "old-token".
    private struct Rig {
        let vault = MemoryVault()
        let server = FakeKeyringServer()
        let tokens = Tokens()
        let journal: any JournalAPI
        let accepted: String
        let refused: any JournalAPI
        let suite = "RepairTests-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepairTests-\(UUID().uuidString)", isDirectory: true)
        let away = URL(string: "https://journal.example.test")!
        var config: AppConfig

        init(
            journal: any JournalAPI = InMemoryJournalAPI(), accepted: String = "new-token",
            refused: any JournalAPI = RefusingJournalAPI()
        ) throws {
            self.journal = journal
            self.accepted = accepted
            self.refused = refused
            config = AppConfig(defaults: UserDefaults(suiteName: suite)!)
            config.serverURL = away
            config.serverHomeURL = URL(string: "http://journal.local:8097")
            config.immichURL = URL(string: "https://immich.example.test")
            config.deviceId = "device-1"
            try vault.storeJournalKey(.generate())
            try vault.store("old-token", for: .deviceToken)
            try vault.store("immich", for: .immichAPIKey)
        }

        /// `openPause`: the unlock's step after the load, before the journal shows.
        @MainActor func model(openPause: (@Sendable () async -> Void)? = nil) -> AppModel {
            let (journal, accepted, refused, tokens, server) = (journal, accepted, refused, tokens, server)
            return AppModel(
                vault: vault, config: config, storeDirectory: directory,
                makeAPI: { _, token in
                    tokens.append(token)
                    return token == accepted ? journal : refused
                },
                makeKeyringServer: { server.at($0, token: $1) },
                makeSetupServer: { server.at($0, token: $1) },
                // The home address never proves itself: every call goes to the away address.
                endpoints: EndpointFactory(makeServerProof: { _, _ in { _ in false } }, immichPing: { _ in false }),
                biometryLockedOut: { false }, notificationCenter: NotificationCenter(),
                notifications: FakeNotifications(), marker: .temporary(), openPause: openPause, moodInferrer: nil)
        }

        /// The entries the journal server holds.
        @MainActor func entriesOnServer() async throws -> Int {
            try await journal.allChanges(since: 0, beforeNextPage: {}).changes.count
        }

        func cleanUp() {
            UserDefaults().removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private let keyring: Keyring
    private let otherKeyring: Keyring

    init() throws {
        keyring = try Keyring.wrap(.generate(), with: .generate())
        otherKeyring = try Keyring.wrap(.generate(), with: .generate())
    }

    private func draft(_ body: String) -> Entry {
        Entry(
            id: UUID(), day: "2026-12-17", timeZone: "Europe/London",
            createdAt: Date(timeIntervalSince1970: 1_797_516_309),
            updatedAt: Date(timeIntervalSince1970: 1_797_516_309), body: body)
    }

    /// Unlocks, saves `bodies` (not synced: the server refuses the token), and syncs once.
    private func unpairedJournal(_ model: AppModel, bodies: [String]) async throws {
        await model.unlock()
        let repository = try #require(model.repository)
        for body in bodies { _ = try await repository.save(draft(body), original: nil) }
        await model.refresh()
        #expect(model.syncNote == .unpaired)
        #expect(repository.unsyncedIDs.count == bodies.count)
    }

    @Test func repairKeepsUnsyncedEntries() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        try await unpairedJournal(model, bodies: ["one", "two"])

        let repair = try #require(model.makeRepairModel())
        #expect(await repair.pair(inviteCode: "  CODE\n") == .paired)
        #expect(repair.errorMessage == nil)
        // Pairing goes to the away address with no token; the keyring read uses the new token there.
        #expect(rig.server.pairings.map(\.call) == [.init(url: rig.away, token: nil)])
        #expect(rig.server.pairings.map(\.code) == ["CODE"])
        #expect(rig.server.reads.first == .init(url: rig.away, token: "new-token"))
        #expect(try rig.vault.secret(.deviceToken) == "new-token")
        #expect(rig.config.deviceId == "device-2")
        // The journal locked; it opens again on the new pairing and sends both entries.
        #expect(model.screen == .locked && model.repository == nil)
        await model.unlock()
        await model.syncTask?.value
        #expect(rig.tokens.list.contains("new-token"))
        #expect(model.syncNote == nil)
        #expect(try await rig.entriesOnServer() == 2)
        #expect(model.repository?.entries.count == 2)
        #expect(model.repository?.unsyncedIDs.isEmpty == true)
    }

    @Test func repairKeepsOneStore() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        try await unpairedJournal(model, bodies: ["one", "two"])
        let store = try #require(model.store)
        let repair = try #require(model.makeRepairModel())
        #expect(await repair.pair(inviteCode: "CODE") == .paired)
        await model.unlock()
        await model.syncTask?.value
        // One store for the folder, before and after: its unsynced entries went up with the new pairing.
        #expect(model.store === store)
        #expect(model.repository?.entries.map(\.body).sorted() == ["one", "two"])
        #expect(try await rig.entriesOnServer() == 2)
    }

    @Test func repairWaitsForTheRunningSync() async throws {
        let gate = GateJournalAPI()
        let rig = try Rig(refused: gate)
        defer { rig.cleanUp() }
        let model = rig.model()
        await model.unlock()
        let store = try #require(model.store)
        // The unlock's sync waits on the server (and does not stop when cancelled).
        while await gate.calls == 0 { await Task.yield() }
        let repairing = Task { await model.replacePairing(FakeKeyringServer.pairResult) }
        while model.screen != .locked { await Task.yield() }
        // The lock screen's unlock waits for the new pairing: the old sync has not ended yet.
        let requests = model.unlockRequest
        await model.unlock()
        #expect(model.screen == .locked && model.repository == nil)
        #expect(rig.vault.readsStarted == 1)
        #expect(try rig.vault.secret(.deviceToken) == "old-token")
        await gate.release()
        await repairing.value
        #expect(try rig.vault.secret(.deviceToken) == "new-token")
        #expect(model.unlockRequest == requests + 1)
        await model.unlock()
        await model.syncTask?.value
        #expect(model.store === store)
        #expect(model.syncNote == nil)
        #expect(rig.tokens.list.last == "new-token")
    }

    @Test func repairWaitsForAnOpenInProgress() async throws {
        let gate = TestGate()
        let reached = Flag(false)
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model(openPause: {
            reached.value = true
            await gate.wait()
        })
        // An unlock has loaded the journal on the old pairing's engine and has not shown it yet.
        let opening = Task { await model.unlock() }
        while !reached.value { await Task.yield() }
        let repairing = Task { await model.replacePairing(FakeKeyringServer.pairResult) }
        for _ in 0..<20 { await Task.yield() }
        // The lock screen's unlock waits for the new pairing: no Face ID yet.
        await model.unlock()
        #expect(rig.vault.readsStarted == 1)
        gate.open()
        await opening.value
        await repairing.value
        #expect(try rig.vault.secret(.deviceToken) == "new-token")
        // The journal the old engine opened is locked: no repository with the old token stays.
        #expect(model.screen == .locked && model.repository == nil)
        await model.unlock()
        await model.syncTask?.value
        #expect(model.syncNote == nil)
        #expect(rig.tokens.list.last == "new-token")
    }

    @Test func repairWithOtherJournalDoesNotSync() async throws {
        var rig = try Rig()
        defer { rig.cleanUp() }
        rig.config.cachedKeyring = keyring
        rig.server.keyringOnServer = otherKeyring
        let model = rig.model()
        try await unpairedJournal(model, bodies: ["kept"])

        let repair = try #require(model.makeRepairModel())
        #expect(await repair.pair(inviteCode: "CODE") == .otherJournal)
        #expect(repair.errorMessage == "This server holds another journal. Your entries stay on this iPhone.")
        #expect(try rig.vault.secret(.deviceToken) == "old-token")
        #expect(rig.config.deviceId == "device-1")
        #expect(model.screen == .journal)
        await model.refresh()
        #expect(!rig.tokens.list.contains("new-token"))
        #expect(try await rig.entriesOnServer() == 0)
        #expect(rig.server.creates.isEmpty)
        #expect(rig.config.cachedKeyring == keyring)
        #expect(model.repository?.entries.map(\.body) == ["kept"])
    }

    @Test func repairUploadsMissingKeyring() async throws {
        var rig = try Rig()
        defer { rig.cleanUp() }
        rig.config.cachedKeyring = keyring
        let model = rig.model()
        try await unpairedJournal(model, bodies: ["one"])
        let repair = try #require(model.makeRepairModel())
        #expect(await repair.pair(inviteCode: "CODE") == .paired)
        #expect(rig.server.creates.isEmpty)
        await model.unlock()
        await model.syncTask?.value
        #expect(rig.server.creates == [keyring])
        #expect(model.keyrings.status == .putBack)
    }

    @Test func repairInvalidInvite() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        let repair = try #require(model.makeRepairModel())
        rig.server.pairError = OpenJournalAPIError.invalidInvite
        #expect(await repair.pair(inviteCode: "CODE") == nil)
        #expect(repair.errorMessage == "This invite code is not valid or has expired.")
        rig.server.pairError = OpenJournalAPIError.pairingLocked
        #expect(await repair.pair(inviteCode: "CODE") == nil)
        #expect(repair.errorMessage == "Too many wrong codes. Make a new invite on the server.")
        rig.server.pairError = nil
        rig.server.offline = true
        #expect(await repair.pair(inviteCode: "CODE") == nil)
        #expect(repair.errorMessage == "Could not reach the server.")
        #expect(try rig.vault.secret(.deviceToken) == "old-token")
        #expect(rig.config.deviceId == "device-1")
    }

    @Test func lockStopsRecoveryKeyCheck() async throws {
        let journalKey = JournalKey.generate()
        let recovery = RecoveryKey.generate()
        let own = try Keyring.wrap(journalKey, with: recovery)
        let typed = recovery.displayText
        // No keyring anywhere, the key typed twice: the check would upload a new keyring. The server's keyring and no
        // copy: the check would keep it as the copy.
        for onServer in [nil, own] {
            let rig = try Rig()
            defer { rig.cleanUp() }
            try rig.vault.storeJournalKey(journalKey)
            rig.server.keyringOnServer = onServer
            let model = rig.model()
            await model.unlock()
            await model.syncTask?.value
            // The check waits on the server's answer; the journal locks; then the answer comes.
            let gate = TestGate()
            rig.server.readGate = gate
            let checking = Task { await model.checkRecoveryKey(typed, again: typed) }
            while rig.server.heldReads == 0 { await Task.yield() }
            model.lockNow()
            gate.open()
            #expect(await checking.value == nil)
            // Nothing went up, no copy was kept, and the keeper holds no key.
            #expect(rig.server.creates.isEmpty)
            #expect(rig.server.keyringOnServer == onServer)
            #expect(rig.config.cachedKeyring == nil)
            let secrets = [recovery.rawRepresentation, journalKey.rawRepresentation]
            #expect(!KeyringKeeperTests.holdsSecret(model.keyrings, texts: [typed], bytes: secrets))
        }
    }

    @Test func keyringCheckedAfterRestoredSync() async throws {
        let journal = RestorableJournalAPI()
        let rig = try Rig(journal: journal, accepted: "old-token")
        defer { rig.cleanUp() }
        rig.server.keyringOnServer = keyring
        let model = rig.model()
        await model.unlock()
        await model.syncTask?.value
        // The first good sync of the unlock reads the keyring (and keeps it as the copy).
        #expect(rig.server.reads.count == 1)
        #expect(rig.config.cachedKeyring == keyring)
        _ = try await #require(model.repository).save(draft("one"), original: nil)
        await model.refresh()
        #expect(model.repository?.lastSync?.restored == false)
        #expect(rig.server.reads.count == 1)
        // The server is restored: the next sync says so, and the keyring is read again.
        await journal.restore()
        await model.refresh()
        #expect(model.repository?.lastSync?.restored == true)
        #expect(rig.server.reads.count == 2)
    }
}

/// A journal server that refuses every token (401).
private struct RefusingJournalAPI: JournalAPI {
    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        throw OpenJournalAPIError.unauthorized
    }
    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        throw OpenJournalAPIError.unauthorized
    }
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        throw OpenJournalAPIError.unauthorized
    }
}

/// A journal server whose pull waits until `release()` (a cancel does not stop it), then refuses the token (401).
private actor GateJournalAPI: JournalAPI {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private(set) var calls = 0

    func release() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        try await wait()
    }
    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        try await wait()
    }
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        throw OpenJournalAPIError.unauthorized
    }

    private func wait() async throws -> Never {
        calls += 1
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
        throw OpenJournalAPIError.unauthorized
    }
}

/// The in-memory server, whose feed id changes on `restore()` as a server restored from a snapshot does.
private actor RestorableJournalAPI: JournalAPI {
    private let memory = InMemoryJournalAPI()
    private var feedId = InMemoryJournalAPI.feedId

    func restore() { feedId = "ffeeddccbbaa99887766554433221100" }

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        let feed = try await memory.allChanges(since: since, beforeNextPage: beforeNextPage)
        return (feed.changes, feed.cursor, feedId)
    }
    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        let feed = try await memory.changePages(since: since, beforeNextPage: beforeNextPage)
        let pages = feed.pages.map {
            ChangesPage(changes: $0.changes, cursor: $0.cursor, more: $0.more, feedId: feedId)
        }
        return (pages, feedId)
    }
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        let result = try await memory.putEntry(id: id, revision: revision, blob: blob)
        return PutResult(seq: result.seq, feedId: feedId)
    }
}
