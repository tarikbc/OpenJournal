import Foundation
import Testing

@testable import OpenJournalCore

private let e2eURL = ProcessInfo.processInfo.environment["OJ_E2E_URL"]

/// Runs against the real Go server that scripts/e2e.sh starts. The tests here and in nested suites
/// (`SyncE2ETests`) share that server, so they run one at a time and none counts on running first.
@Suite(.enabled(if: e2eURL != nil), .serialized) struct E2ETests {
    @Test func fullRoundTrip() async throws {
        let env = ProcessInfo.processInfo.environment
        let urlText = try #require(env["OJ_E2E_URL"])
        let url = try #require(URL(string: urlText))
        let invite = try #require(env["OJ_E2E_INVITE"])

        let anon = OpenJournalClient(baseURL: url, token: nil)
        #expect(try await anon.health().isEmpty == false)
        let pair = try await anon.pair(code: invite, deviceName: "e2e")
        #expect(pair.deviceId.count == 32)
        let client = OpenJournalClient(baseURL: url, token: pair.token)

        // The server proves it is this device's own without the token, on its home listener only; a proof for
        // another token or device fails, and the main (away) listener gives no proof at all.
        let homeURL = try #require(env["OJ_E2E_HOME_URL"].flatMap { URL(string: $0) })
        #expect(await ProofProbe.openJournal(deviceId: pair.deviceId, token: pair.token)(homeURL))
        #expect(!(await ProofProbe.openJournal(deviceId: pair.deviceId, token: "not-the-token")(homeURL)))
        #expect(
            !(await ProofProbe.openJournal(deviceId: String(repeating: "0", count: 32), token: pair.token)(homeURL)))
        #expect(!(await ProofProbe.openJournal(deviceId: pair.deviceId, token: pair.token)(url)))

        #expect(try await client.keyring() == nil)
        let key = JournalKey.generate()
        let keyring = try Keyring.wrap(key, with: RecoveryKey.generate())
        try await client.createKeyring(keyring)
        #expect(try await client.keyring() == keyring)
        await #expect(throws: OpenJournalAPIError.exists) { try await client.createKeyring(keyring) }

        let id = UUID()
        let payload = EntryPayload.entry(
            Entry(
                id: id, day: "2026-12-17", timeZone: "Europe/London",
                createdAt: Date(timeIntervalSince1970: 1_797_516_309.125),
                updatedAt: Date(timeIntervalSince1970: 1_797_516_360.5),
                title: "River", body: "Walked along the river."))
        let blob = try EntryCipher.seal(payload, id: id, revision: 1, key: key)
        let put = try await client.putEntry(id: id, revision: 1, blob: blob)
        #expect(put.feedId.count == 32 && put.feedId.allSatisfy { "0123456789abcdef".contains($0) })

        // Other E2E tests may have stored entries on this server before: find this one by id.
        let page = try await client.changes(since: 0)
        #expect(page.changes.filter { $0.id == id }.count == 1)
        #expect(page.more == false)
        #expect(page.cursor == put.seq)
        #expect(page.feedId == put.feedId)
        #expect(try await client.allChanges(since: 0).feedId == put.feedId)
        let change = try #require(page.changes.first { $0.id == id })
        #expect(change.id == id)
        #expect(change.revision == 1)
        #expect(try EntryCipher.open(change.blob, id: id, revision: change.revision, key: key) == payload)

        // A retry of the same request (a lost response) gets the same answer.
        #expect(try await client.putEntry(id: id, revision: 1, blob: blob) == put)
        // Another blob at the same revision is a conflict.
        let other = try EntryCipher.seal(payload, id: id, revision: 1, key: key)
        await #expect(throws: OpenJournalAPIError.conflict(currentRevision: 1)) {
            _ = try await client.putEntry(id: id, revision: 1, blob: other)
        }

        let attachmentID = UUID()
        let data = Data((0..<(2 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let sealed = try AttachmentCipher.seal(data, id: attachmentID, key: key)
        try await client.putAttachment(id: attachmentID, data: sealed)
        // A retry of an attachment upload: the attachment is already stored.
        await #expect(throws: OpenJournalAPIError.exists) { try await client.putAttachment(id: attachmentID, data: sealed) }
        let back = try await client.attachment(id: attachmentID)
        #expect(back == sealed)
        #expect(try AttachmentCipher.open(back, id: attachmentID, key: key) == data)
    }
}
