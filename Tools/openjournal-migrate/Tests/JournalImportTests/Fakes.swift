import Foundation
import JournalImport
import OpenJournalCore

/// Immich assets by id, for the check of "Show more from Immich" picks. `ImmichAsset` has no
/// public memberwise init, so each asset is decoded from the JSON Immich would send.
actor FakeLookup: AssetLookup {
    private let assets: [String: ImmichAsset]
    private let failure: (any Error)?
    /// The ids asked for, in order.
    private(set) var calls: [String] = []

    init(_ assets: [ImmichAsset] = [], failure: (any Error)? = nil) {
        self.assets = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.failure = failure
    }

    func asset(id: String) async throws -> ImmichAsset? {
        calls.append(id)
        if let failure { throw failure }
        return assets[id]
    }

    /// An asset as `GET /api/assets/{id}` returns it.
    static func asset(id: String, type: ImmichAssetType = .image, trashed: Bool = false) -> ImmichAsset {
        let json = """
            {"id": "\(id)", "type": "\(type.rawValue)", "localDateTime": "2026-03-02T15:00:00.000Z",
             "fileCreatedAt": "2026-03-02T18:00:00.000Z", "checksum": "AAAAAAAAAAAAAAAAAAAAAAAAAAA=",
             "isTrashed": \(trashed)}
            """
        return try! JSONDecoder().decode(ImmichAsset.self, from: Data(json.utf8))
    }
}

/// An OpenJournal server in memory, with the server's rules for entries (revision above the
/// stored one; a byte-identical retry answers 200) and attachments (create-once, `exists`).
/// It logs every call and can fail a given call, before or after it stores.
actor FakeImportServer: ImportServer {
    enum Call: Equatable {
        case pair, keyring
        case allChanges(since: Int64)
        case putEntry(UUID, revision: UInt64)
        case putAttachment(UUID)
        case attachment(UUID)
    }

    enum Kind: Hashable { case pair, keyring, allChanges, putEntry, putAttachment, attachment }

    struct Stored: Equatable {
        var revision: UInt64
        var seq: Int64
        var blob: Data
    }

    private struct Failure {
        let error: any Error
        let afterStoring: Bool
    }

    private(set) var entries: [UUID: Stored] = [:]
    private(set) var attachments: [UUID: Data] = [:]
    private(set) var calls: [Call] = []
    private(set) var feedId = String(repeating: "a", count: 32)
    private var storedKeyring: Keyring?
    private var seq: Int64 = 0
    private var numbers: [Kind: Int] = [:]
    private var failures: [Kind: [Int: Failure]] = [:]
    private var feedIdChanges: [Int: String] = [:]

    init(keyring: Keyring? = nil) { storedKeyring = keyring }

    /// The `number`-th call of `kind` (counted from 1 over the whole life of the fake) throws
    /// `error`; with `afterStoring`, a `putEntry` or `putAttachment` stores first (a lost answer).
    func fail(_ kind: Kind, call number: Int = 1, with error: any Error, afterStoring: Bool = false) {
        failures[kind, default: [:]][number] = Failure(error: error, afterStoring: afterStoring)
    }

    /// Before the `number`-th `putEntry` stores, the server gets a new feed id (a restore).
    func changeFeedId(onPutEntry number: Int, to id: String) { feedIdChanges[number] = id }

    func count(_ kind: Kind) -> Int { numbers[kind] ?? 0 }

    /// The journal is set up (or reset) in the app meanwhile: the server's keyring.
    func setKeyring(_ keyring: Keyring?) { storedKeyring = keyring }

    /// The ids of the `putEntry` calls, in order.
    var putEntryIds: [UUID] {
        calls.compactMap {
            if case .putEntry(let id, _) = $0 { return id }
            return nil
        }
    }

    // MARK: ImportServer

    /// The `pair` calls as `code|deviceName`, in order (also the refused ones).
    private(set) var pairings: [String] = []

    func pair(code: String, deviceName: String) async throws -> PairResult {
        pairings.append("\(code)|\(deviceName)")
        try check(.pair, .pair)
        let json = #"{"deviceId":"0123456789abcdef0123456789abcdef","token":"fake-token"}"#
        return try JSONDecoder().decode(PairResult.self, from: Data(json.utf8))
    }

    func keyring() async throws -> Keyring? {
        try check(.keyring, .keyring)
        return storedKeyring
    }

    func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String) {
        try check(.allChanges, .allChanges(since: since))
        let changes = entries.filter { $0.value.seq > since }
            .map { Change(id: $0.key, revision: $0.value.revision, seq: $0.value.seq, blob: $0.value.blob) }
            .sorted { $0.seq < $1.seq }
        return (changes, changes.last?.seq ?? since, feedId)
    }

    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        let failure = try check(.putEntry, .putEntry(id, revision: revision))
        // As `OpenJournalClient`: a blob over the limit is refused without sending.
        guard blob.count <= OpenJournalLimits.maxEntryBlobBytes else { throw OpenJournalAPIError.tooLarge }
        if let newId = feedIdChanges[count(.putEntry)] { feedId = newId }
        let current = entries[id]
        if let current, current.revision == revision, current.blob == blob {
            return PutResult(seq: current.seq, feedId: feedId)
        }
        guard revision > (current?.revision ?? 0) else {
            throw OpenJournalAPIError.conflict(currentRevision: current?.revision ?? 0)
        }
        seq += 1
        entries[id] = Stored(revision: revision, seq: seq, blob: blob)
        if let failure { throw failure.error }
        return PutResult(seq: seq, feedId: feedId)
    }

    func putAttachment(id: UUID, data: Data) async throws {
        let failure = try check(.putAttachment, .putAttachment(id))
        guard attachments[id] == nil else { throw OpenJournalAPIError.exists }
        attachments[id] = data
        if let failure { throw failure.error }
    }

    func attachment(id: UUID) async throws -> Data {
        try check(.attachment, .attachment(id))
        guard let data = attachments[id] else { throw OpenJournalAPIError.notFound }
        return data
    }

    /// Logs the call; throws a failure that comes before storing, returns one that comes after.
    @discardableResult
    private func check(_ kind: Kind, _ call: Call) throws -> Failure? {
        calls.append(call)
        numbers[kind, default: 0] += 1
        guard let failure = failures[kind]?[numbers[kind] ?? 0] else { return nil }
        if !failure.afterStoring { throw failure.error }
        return failure
    }

    // MARK: What the app or the server does meanwhile

    /// Stores a version as the app would (sealed with `key`), at `revision`, with a new seq.
    func store(_ payload: EntryPayload, id: UUID, revision: UInt64, key: JournalKey) throws {
        storeBlob(try EntryCipher.seal(payload, id: id, revision: revision, key: key), id: id, revision: revision)
    }

    func storeBlob(_ blob: Data, id: UUID, revision: UInt64) {
        seq += 1
        entries[id] = Stored(revision: revision, seq: seq, blob: blob)
    }

    func storeAttachment(_ data: Data, id: UUID) { attachments[id] = data }

    /// The entry is gone (a restore from an older snapshot).
    func remove(_ id: UUID) { entries[id] = nil }

    /// A restore from a snapshot: the entries of the snapshot, and a new feed id.
    func restore(_ snapshot: [UUID: Stored], feedId newId: String) {
        entries = snapshot
        feedId = newId
    }

    /// The stored version of `id`, opened with `key`.
    func payload(_ id: UUID, key: JournalKey) throws -> EntryPayload? {
        guard let stored = entries[id] else { return nil }
        return try EntryCipher.open(stored.blob, id: id, revision: stored.revision, key: key)
    }
}

/// Records each upload and answers `im-up-<file base name>`, or throws `failure`. Every looked-up
/// asset is live.
actor FakeUploader: MediaUploading {
    struct Upload: Equatable {
        let file: URL
        let createdAt: Date
    }

    private(set) var calls: [Upload] = []
    private(set) var checks: [String] = []
    private let failure: (any Error)?

    init(failure: (any Error)? = nil) { self.failure = failure }

    func upload(file: URL, createdAt: Date) async throws -> UploadedMedia {
        calls.append(Upload(file: file, createdAt: createdAt))
        if let failure { throw failure }
        return .asset("im-up-" + file.deletingPathExtension().lastPathComponent)
    }

    func assetState(id: String) async throws -> ImmichAssetState {
        checks.append(id)
        return .live
    }

    /// The base names of the uploaded files, in order.
    var names: [String] { calls.map { $0.file.deletingPathExtension().lastPathComponent } }
}

/// The Keychain in memory: generic passwords by service and account. `account == nil` reads the
/// first item of the service (in the order written).
final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(service: String, account: String, value: String)] = []
    /// What was deleted, as `service|account`.
    private var deletions: [String] = []
    /// Thrown by every `write` (a Keychain that refuses).
    private var writeFailure: (any Error)?

    init(_ items: [(service: String, account: String, value: String)] = []) { self.items = items }

    func failWrites(with error: any Error) { lock.withLock { writeFailure = error } }

    func read(service: String, account: String?) throws -> String? {
        lock.withLock { items.first { $0.service == service && (account == nil || $0.account == account) }?.value }
    }

    func write(_ value: String, service: String, account: String) throws {
        try lock.withLock {
            if let writeFailure { throw writeFailure }
            if let index = items.firstIndex(where: { $0.service == service && $0.account == account }) {
                items[index].value = value
            } else {
                items.append((service, account, value))
            }
        }
    }

    func delete(service: String, account: String) throws {
        lock.withLock {
            items.removeAll { $0.service == service && $0.account == account }
            deletions.append("\(service)|\(account)")
        }
    }

    var deleted: [String] { lock.withLock { deletions } }
    var count: Int { lock.withLock { items.count } }
}
