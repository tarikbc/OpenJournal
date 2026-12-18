import Foundation
import Testing

@testable import OpenJournalCore

#if os(macOS)
extension E2ETests {
    /// Two devices sync through the real Go server of scripts/e2e.sh. Then the server is restarted on an older
    /// snapshot of its database, as a restore would do, and both devices sync again.
    /// Nested in `E2ETests`, so it is enabled with `OJ_E2E_URL` and never runs at the same time as other E2E tests.
    @Suite struct SyncE2ETests {
        @Test func realServerRestoreFlow() async throws {
            let env = ProcessInfo.processInfo.environment
            let url = try #require(env["OJ_E2E_URL"].flatMap { URL(string: $0) })
            let invites = [try #require(env["OJ_E2E_INVITE2"]), try #require(env["OJ_E2E_INVITE3"])]
            let snapshotCommand = try #require(env["OJ_E2E_SNAPSHOT_CMD"])
            let restoreCommand = try #require(env["OJ_E2E_RESTORE_CMD"])
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(
                "SyncE2ETests-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let key = JournalKey.generate()
            var devices: [E2EDevice] = []
            for (n, invite) in invites.enumerated() {
                let pair = try await OpenJournalClient(baseURL: url, token: nil)
                    .pair(code: invite, deviceName: "sync-e2e-\(n)")
                devices.append(
                    try E2EDevice(
                        api: OpenJournalClient(baseURL: url, token: pair.token),
                        directory: root.appendingPathComponent("\(n)", isDirectory: true), key: key))
            }
            let a = devices[0]
            let b = devices[1]

            // Entries go both ways.
            let a1 = UUID()
            let a2 = UUID()
            let b1 = UUID()
            try await a.write(a1, "A one", at: 0)
            try await a.write(a2, "A two", at: 0)
            #expect(try await a.sync().pushed == 2)
            try await b.write(b1, "B one", at: 0)
            let first = try await b.sync()
            #expect(first.pulled == 2)
            #expect(first.pushed == 1)
            #expect(try await a.sync().pulled == 1)

            try await run(snapshotCommand)

            // After the snapshot: A edits one entry and adds one; B adds one and edits one of A's.
            let a3 = UUID()
            let b2 = UUID()
            try await a.write(a1, "A one, edited", at: 1)
            try await a.write(a3, "A three", at: 1)
            _ = try await a.sync()
            try await b.write(b2, "B two", at: 2)
            try await b.write(a2, "A two, edited by B", at: 2)
            _ = try await b.sync()
            _ = try await a.sync()
            let ids = [a1, a2, a3, b1, b2]
            let expected = [
                a1: "A one, edited", a2: "A two, edited by B", a3: "A three", b1: "B one", b2: "B two",
            ]
            for device in [a, b] {
                #expect(try await device.texts(of: ids) == expected)
            }
            let feedBefore = try #require(await a.store.feedId)

            // The server goes back to the snapshot: a1 and a2 at revision 1, no a3 and no b2, a new feed id.
            try await run(restoreCommand)

            let aReport = try await a.sync()
            let bReport = try await b.sync()

            #expect(aReport.restored)
            #expect(bReport.restored)
            #expect(await a.store.feedId != feedBefore)
            #expect(await a.store.feedId == (await b.store.feedId))
            // A pushes a1 and a2 again at revision 2, and a3 and b2 from revision 1; B finds nothing missing.
            #expect(aReport.pushed == 4)
            #expect(bReport.pushed == 0)
            for report in [aReport, bReport] {
                #expect(report.conflictCopies.isEmpty)
                #expect(report.rejected.isEmpty)
            }
            for device in [a, b] {
                #expect(try await device.texts(of: ids) == expected)
            }
            #expect(try await a.serverTexts(of: ids) == expected)
        }
    }
}

/// One device: its own local store and engine, with the journal key shared by both devices.
private struct E2EDevice: Sendable {
    let api: OpenJournalClient
    let store: LocalStore
    let engine: SyncEngine
    let key: JournalKey

    init(api: OpenJournalClient, directory: URL, key: JournalKey) throws {
        self.api = api
        self.store = try LocalStore(directory: directory)
        self.engine = SyncEngine(api: api, store: store)
        self.key = key
    }

    func sync() async throws -> SyncReport { try await engine.sync(key: key) }

    /// A local save with the local-edit revision rule (as `Lab.save` in SyncEngineTests.swift),
    /// `minutes` after a fixed time.
    func write(_ id: UUID, _ body: String, at minutes: Int) async throws {
        let payload = EntryPayload.entry(
            makeEntry(id, body, updatedAt: defaultUpdatedAt.addingTimeInterval(Double(minutes) * 60)))
        let record = await store.record(id)
        let revision = (record?.revision ?? 0) + 1
        let base = record.map { $0.dirty ? $0.baseRevision : $0.revision } ?? 0
        let blob = try EntryCipher.seal(payload, id: id, revision: revision, key: key)
        try await store.put(
            id: id, revision: revision, baseRevision: base, blob: blob, dirty: true,
            contentHash: try payload.contentHash(key: key))
    }

    /// The body of each of `ids` stored on this device.
    func texts(of ids: [UUID]) async throws -> [UUID: String] {
        var result: [UUID: String] = [:]
        for id in ids {
            guard let record = await store.record(id), let blob = try await store.blob(id) else { continue }
            if case .entry(let entry) = try EntryCipher.open(blob, id: id, revision: record.revision, key: key) {
                result[id] = entry.body
            }
        }
        return result
    }

    /// The body of each of `ids` on the server. Other E2E tests may have stored entries with other keys.
    func serverTexts(of ids: [UUID]) async throws -> [UUID: String] {
        var result: [UUID: String] = [:]
        for change in try await api.allChanges(since: 0).changes where ids.contains(change.id) {
            if case .entry(let entry) = try EntryCipher.open(
                change.blob, id: change.id, revision: change.revision, key: key)
            {
                result[change.id] = entry.body
            }
        }
        return result
    }
}

private struct CommandFailed: Error, CustomStringConvertible {
    let status: Int32
    var description: String { "the E2E command exited with status \(status)" }
}

/// Runs a command of scripts/e2e.sh with /bin/sh and waits for it.
private func run(_ command: String) async throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    let status: Int32 = try await withCheckedThrowingContinuation { continuation in
        process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            continuation.resume(throwing: error)
        }
    }
    guard status == 0 else { throw CommandFailed(status: status) }
}
#endif
