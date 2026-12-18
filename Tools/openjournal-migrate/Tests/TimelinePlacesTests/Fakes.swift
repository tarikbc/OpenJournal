import Foundation
import JournalImport
import OpenJournalCore
import Synchronization

@testable import TimelinePlaces

/// A clock that never waits: `now` is the sum of all sleeps so far.
final class FakeClock: Sendable {
    private let state = Mutex<[Duration]>([])

    /// Every sleep, in order.
    var sleeps: [Duration] { state.withLock { $0 } }

    var now: Duration { state.withLock { $0.reduce(.zero, +) } }

    var clock: NamingClock {
        NamingClock(
            now: { [self] in now },
            sleep: { [self] duration in
                try Task.checkCancellation()
                state.withLock { $0.append(duration) }
            })
    }
}

/// Apple's reverse geocoding in memory. A point within 1 m of a table position gets that name;
/// any other point gets `defaultName` (nil by default). Calls can fail by call number (1-based),
/// for one position (every call within 1 m), or all of them.
actor FakeGeocoder: PlaceGeocoding {
    struct Failure: Error, Equatable {}

    private let table: [(position: GeoPosition, name: PlaceName)]
    private let defaultName: PlaceName?
    private let failingCalls: Set<Int>
    private let failingPosition: GeoPosition?
    private let failsAll: Bool
    private let error: any Error
    private let clock: FakeClock?

    /// The points asked for, in order.
    private(set) var calls: [GeoPosition] = []
    /// The clock's `now` at each call (zero without a clock).
    private(set) var times: [Duration] = []

    init(
        _ table: [(GeoPosition, PlaceName)] = [], defaultName: PlaceName? = nil,
        failingCalls: Set<Int> = [], failingAt failingPosition: GeoPosition? = nil,
        failsAll: Bool = false, error: any Error = Failure(), clock: FakeClock? = nil
    ) {
        self.table = table.map { (position: $0.0, name: $0.1) }
        self.defaultName = defaultName
        self.failingCalls = failingCalls
        self.failingPosition = failingPosition
        self.failsAll = failsAll
        self.error = error
        self.clock = clock
    }

    func name(at position: GeoPosition) async throws -> PlaceName? {
        calls.append(position)
        times.append(clock?.now ?? .zero)
        if failsAll || failingCalls.contains(calls.count)
            || failingPosition.map({ $0.meters(to: position) <= 1 }) == true
        {
            throw error
        }
        return table.first { $0.position.meters(to: position) <= 1 }?.name ?? defaultName
    }
}

/// Lines said by a `progress` closure.
final class Lines: Sendable {
    private let state = Mutex<[String]>([])
    var all: [String] { state.withLock { $0 } }
    func add(_ line: String) { state.withLock { $0.append(line) } }
}

// Copied from Packages/OpenJournalCore/Tests/OpenJournalCoreTests/FakeJournalServer.swift (wire rules); keep in step.
/// An OpenJournal server in memory with the wire rules of Core's `FakeJournalServer`
/// (`server/internal/store/entries.go`): one current row per id, a global seq, pages of at most
/// `pageSize` changes, a put refused with `conflict` unless its revision is above the stored one (a
/// byte-identical retry answers as before), a blob over the limit refused with `tooLarge`, and a feed
/// id that changes on restore. Plus what the places command needs: `pair`, `keyring`, a revoked
/// device, puts that fail after a count, and rows the app writes meanwhile.
actor FakePlacesServer: PlacesServer {
    static let inviteCode = "ABCD-EFGH"

    private(set) var feedId = FakePlacesServer.newFeedId()
    var pageSize = 200

    private var rows: [UUID: Change] = [:]
    /// Every accepted put, in seq order. `restore(toSeq:)` rebuilds `rows` from it.
    private var history: [Change] = []
    private var putHook: (@Sendable (UUID) async -> Void)?
    private var pageHook: (@Sendable (_ pull: Int, _ page: Int) async throws -> Void)?
    private let storedKeyring: Keyring?
    private var unauthorized = false
    private var pairError: (any Error)?
    /// A put whose number (`putCount`) is above this throws `putError` before it stores.
    private var lastPutThatWorks: Int?
    private var putError: any Error = URLError(.networkConnectionLost)

    /// Every `putEntry` call, also the refused ones.
    private(set) var putCount = 0
    /// Every `changePages` call (a pull), also the refused ones.
    private(set) var pullCount = 0
    /// The device name of every `pair` call, in order (also the refused ones).
    private(set) var pairedNames: [String] = []

    init(keyring: Keyring? = nil) { storedKeyring = keyring }

    func setPageSize(_ n: Int) { pageSize = n }
    /// The device is revoked: every call throws `OpenJournalAPIError.unauthorized`.
    func setUnauthorized(_ on: Bool) { unauthorized = on }
    /// Every `pair` throws `error` (after the device-name log), as the server refusing an invite.
    func setPairError(_ error: (any Error)?) { pairError = error }
    /// Runs inside each put that passes the first check, before it stores (as the app's push
    /// landing at that moment). The put checks again after it.
    func setPutHook(_ hook: (@Sendable (UUID) async -> Void)?) { putHook = hook }
    /// Runs before each page a pull serves, with the pull's number (`pullCount`) and the page's
    /// number in it (both from 1): an app's push, a restore or a revoke landing at that moment.
    /// An error it throws stops the pull (a network drop).
    func setPageHook(_ hook: (@Sendable (_ pull: Int, _ page: Int) async throws -> Void)?) { pageHook = hook }
    /// The next `n` puts work; every later put throws `error` before it stores (by default
    /// `URLError(.networkConnectionLost)`: the network drops).
    func failPutsAfter(_ n: Int, with error: any Error = URLError(.networkConnectionLost)) {
        lastPutThatWorks = putCount + n
        putError = error
    }
    func stopFailingPuts() { lastPutThatWorks = nil }

    /// The seq of the latest accepted put that is still in the history (0 for none).
    var lastSeq: Int64 { history.last?.seq ?? 0 }

    var ids: [UUID] { Array(rows.keys) }

    func current(_ id: UUID) -> (revision: UInt64, blob: Data)? {
        rows[id].map { ($0.revision, $0.blob) }
    }

    /// Models restoring an older snapshot: each id returns to its latest version with `seq <= toSeq`.
    func restore(toSeq: Int64) {
        history.removeAll { $0.seq > toSeq }
        rows = [:]
        for change in history { rows[change.id] = change }
        feedId = Self.newFeedId()
    }

    /// Stores `payload` sealed with `key` at `revision`, with a new seq, as the app's push would.
    /// It never runs the put hook and is not counted in `putCount`.
    func appStore(_ payload: EntryPayload, id: UUID, revision: UInt64, key: JournalKey) throws {
        let blob = try EntryCipher.seal(payload, id: id, revision: revision, key: key)
        let change = Change(id: id, revision: revision, seq: nextSeq, blob: blob)
        rows[id] = change
        history.append(change)
    }

    // MARK: PlacesServer

    func pair(code: String, deviceName: String) async throws -> PairResult {
        pairedNames.append(deviceName)
        try checkAuthorized()
        if let pairError { throw pairError }
        guard code == Self.inviteCode else { throw OpenJournalAPIError.invalidInvite }
        let json = #"{"deviceId":"0123456789abcdef0123456789abcdef","token":"token-1"}"#
        return try JSONDecoder().decode(PairResult.self, from: Data(json.utf8))
    }

    func keyring() async throws -> Keyring? {
        try checkAuthorized()
        return storedKeyring
    }

    // MARK: JournalAPI

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        let feed = try await changePages(since: since, beforeNextPage: beforeNextPage)
        return (feed.pages.flatMap(\.changes), feed.pages.last?.cursor ?? since, feed.feedId)
    }

    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        pullCount += 1
        let pull = pullCount
        var pages: [ChangesPage] = []
        var cursor = since
        while true {
            if !pages.isEmpty { try await beforeNextPage() }
            if let hook = pageHook { try await hook(pull, pages.count + 1) }
            // Each page is a request with the device token.
            try checkAuthorized()
            let page = servePage(since: cursor)
            guard pages.first.map({ $0.feedId == page.feedId }) ?? true else { throw OpenJournalAPIError.feedChanged }
            pages.append(page)
            guard page.more else { return (pages, page.feedId) }
            guard page.cursor > cursor else { throw OpenJournalAPIError.invalidResponse }
            cursor = page.cursor
        }
    }

    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        putCount += 1
        try checkAuthorized()
        if let last = lastPutThatWorks, putCount > last { throw putError }
        guard blob.count <= OpenJournalLimits.maxEntryBlobBytes else { throw OpenJournalAPIError.tooLarge }
        if let existing = try check(id: id, revision: revision, blob: blob) {
            return existing
        }
        if let hook = putHook { await hook(id) }
        // The hook can suspend: check again, as the real server decides at write time.
        if let existing = try check(id: id, revision: revision, blob: blob) {
            return existing
        }
        let change = Change(id: id, revision: revision, seq: nextSeq, blob: blob)
        rows[id] = change
        history.append(change)
        return PutResult(seq: change.seq, feedId: feedId)
    }

    // MARK: Helpers

    private var nextSeq: Int64 { (rows.values.map(\.seq).max() ?? 0) + 1 }

    private func checkAuthorized() throws {
        if unauthorized { throw OpenJournalAPIError.unauthorized }
    }

    /// Returns the stored result for an identical retry, throws on a conflict, or nil when the put is new.
    private func check(id: UUID, revision: UInt64, blob: Data) throws -> PutResult? {
        guard let current = rows[id] else { return nil }
        if revision == current.revision && blob == current.blob {
            return PutResult(seq: current.seq, feedId: feedId)
        }
        if revision <= current.revision { throw OpenJournalAPIError.conflict(currentRevision: current.revision) }
        return nil
    }

    private func servePage(since: Int64) -> ChangesPage {
        let rest = rows.values.filter { $0.seq > since }.sorted { $0.seq < $1.seq }
        let page = Array(rest.prefix(pageSize))
        return ChangesPage(
            changes: page, cursor: page.last?.seq ?? since, more: rest.count > page.count, feedId: feedId)
    }

    private static func newFeedId() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }
}

/// A journal on a `FakePlacesServer`, a journal key, and a temp folder for the local stores.
@MainActor
final class JournalRig {
    let server: FakePlacesServer
    let key = JournalKey.generate()
    let folder: URL
    private var stores = 0

    init(keyring: Keyring? = nil) throws {
        server = FakePlacesServer(keyring: keyring)
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("places-editor-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// The app has pushed each entry once (revision 1).
    func seed(_ entries: [Entry]) async throws {
        for entry in entries {
            try await server.appStore(.entry(entry), id: entry.id, revision: 1, key: key)
        }
    }

    /// The app pushes `payload` at `revision` (an edit on the phone meanwhile).
    func appStore(_ payload: EntryPayload, id: UUID, revision: UInt64) async throws {
        try await server.appStore(payload, id: id, revision: revision, key: key)
    }

    /// A repository over a new, empty `LocalStore` in a new subfolder; with `readOnly`, its sync
    /// goes through `ReadOnlyJournalAPI`.
    func repository(readOnly: Bool = false) throws -> JournalRepository {
        stores += 1
        let store = try LocalStore(directory: folder.appendingPathComponent("store-\(stores)", isDirectory: true))
        let api: any JournalAPI = readOnly ? ReadOnlyJournalAPI(server) : server
        return JournalRepository(store: store, engine: SyncEngine(api: api, store: store), key: key)
    }

    /// The server's row for `id`: its revision and payload (nil when it does not open with `key`).
    func serverEntry(_ id: UUID) async throws -> (revision: UInt64, payload: EntryPayload?)? {
        guard let row = await server.current(id) else { return nil }
        return (row.revision, try? EntryCipher.open(row.blob, id: id, revision: row.revision, key: key))
    }

    /// Every entry the server holds that opens and is not deleted.
    func serverEntries() async throws -> [Entry] {
        var entries: [Entry] = []
        for id in await server.ids {
            if case .entry(let entry)? = try await serverEntry(id)?.payload { entries.append(entry) }
        }
        return entries
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

// Copied from Tests/JournalImportTests/Fakes.swift (MemorySecretStore); keep in step.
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
