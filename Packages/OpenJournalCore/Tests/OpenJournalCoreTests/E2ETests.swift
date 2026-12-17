import Foundation
import Testing

@testable import OpenJournalCore

private let e2eURL = ProcessInfo.processInfo.environment["OJ_E2E_URL"]

@Suite(.enabled(if: e2eURL != nil)) struct E2ETests {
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

        let page = try await client.changes(since: 0)
        #expect(page.changes.count == 1)
        #expect(page.more == false)
        #expect(page.cursor == put.seq)
        #expect(page.feedId == put.feedId)
        #expect(try await client.allChanges(since: 0).feedId == put.feedId)
        let change = try #require(page.changes.first)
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
        let sealed = try SealedBlob.seal(
            data, key: key.symmetricKey, keyVersion: key.keyVersion, kind: .attachment,
            id: attachmentID.uuidString.lowercased(), revision: 0)
        try await client.putAttachment(id: attachmentID, data: sealed)
        // A retry of an attachment upload: the attachment is already stored.
        await #expect(throws: OpenJournalAPIError.exists) { try await client.putAttachment(id: attachmentID, data: sealed) }
        let back = try await client.attachment(id: attachmentID)
        #expect(back == sealed)
        #expect(
            try SealedBlob.open(
                back, key: key.symmetricKey, kind: .attachment, id: attachmentID.uuidString.lowercased(), revision: 0)
                == data)
    }
}
