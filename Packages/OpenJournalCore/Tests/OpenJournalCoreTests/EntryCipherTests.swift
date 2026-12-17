import Foundation
import Testing

@testable import OpenJournalCore

private let entryID = UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!

private func entry(id: UUID) -> Entry {
    Entry(
        id: id, day: "2026-12-17", timeZone: "Europe/London",
        createdAt: Date(timeIntervalSince1970: 1_797_516_309.125),
        updatedAt: Date(timeIntervalSince1970: 1_797_516_360.5),
        title: "River", body: "Walked along the river.")
}

@Test func entryCipherRoundTripAndIDCheck() throws {
    let key = JournalKey.generate(keyVersion: 2)
    let payload = EntryPayload.entry(entry(id: entryID))
    let blob = try EntryCipher.seal(payload, id: entryID, revision: 5, key: key)
    #expect(try SealedBlob.keyVersion(of: blob) == 2)
    #expect(try EntryCipher.open(blob, id: entryID, revision: 5, key: key) == payload)

    // The AAD id is the lowercase UUID string.
    #expect(
        try SealedBlob.open(
            blob, key: key.symmetricKey, kind: .entry, id: entryID.uuidString.lowercased(), revision: 5)
            .isEmpty == false)

    // seal refuses a payload whose id differs from the id argument.
    let other = UUID()
    #expect(throws: CryptoFormatError.payloadIDMismatch) {
        try EntryCipher.seal(payload, id: other, revision: 5, key: key)
    }

    // open refuses a blob whose decrypted id differs (built with SealedBlob.seal directly).
    let json = try JournalJSON.encode(payload)
    let mismatched = try SealedBlob.seal(
        json, key: key.symmetricKey, keyVersion: key.keyVersion, kind: .entry,
        id: other.uuidString.lowercased(), revision: 5)
    #expect(throws: CryptoFormatError.payloadIDMismatch) {
        try EntryCipher.open(mismatched, id: other, revision: 5, key: key)
    }
}

@Test func entryCipherTombstone() throws {
    let key = JournalKey.generate()
    let deletedAt = Date(timeIntervalSince1970: 1_797_520_000.5)
    let payload = EntryPayload.deleted(id: entryID, deletedAt: deletedAt)
    let blob = try EntryCipher.seal(payload, id: entryID, revision: 6, key: key)
    #expect(try EntryCipher.open(blob, id: entryID, revision: 6, key: key) == payload)
    #expect(throws: CryptoFormatError.payloadIDMismatch) {
        try EntryCipher.seal(.deleted(id: UUID(), deletedAt: deletedAt), id: entryID, revision: 6, key: key)
    }
}

@Test func entryCipherWrongRevisionFails() throws {
    let key = JournalKey.generate()
    let blob = try EntryCipher.seal(.entry(entry(id: entryID)), id: entryID, revision: 1, key: key)
    #expect(throws: CryptoFormatError.authenticationFailed) {
        try EntryCipher.open(blob, id: entryID, revision: 2, key: key)
    }
}

@Test func entryCipherChecksKeyVersionBeforeDecrypting() throws {
    // Same key bytes, other version: AES-GCM alone would open it, so the version check must refuse it.
    let v2 = JournalKey.generate(keyVersion: 2)
    let v3 = try JournalKey(rawRepresentation: v2.rawRepresentation, keyVersion: 3)
    let blob = try EntryCipher.seal(.entry(entry(id: entryID)), id: entryID, revision: 1, key: v2)
    #expect(throws: CryptoFormatError.keyVersionMismatch(found: 2)) {
        try EntryCipher.open(blob, id: entryID, revision: 1, key: v3)
    }
    // Format errors still come first.
    #expect(throws: CryptoFormatError.truncated) { try EntryCipher.open(Data([0x4F]), id: entryID, revision: 1, key: v3) }
}
