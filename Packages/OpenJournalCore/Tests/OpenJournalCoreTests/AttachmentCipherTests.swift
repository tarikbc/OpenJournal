import Foundation
import Testing

@testable import OpenJournalCore

private let attachmentID = UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301")!

@Test func attachmentCipherRoundTrip() throws {
    let key = JournalKey.generate(keyVersion: 2)
    let data = Data((0..<5000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    let blob = try AttachmentCipher.seal(data, id: attachmentID, key: key)
    #expect(try SealedBlob.keyVersion(of: blob) == 2)
    #expect(try AttachmentCipher.open(blob, id: attachmentID, key: key) == data)
    // kind attachment, the lowercase UUID string and revision 0 are the AAD.
    #expect(
        try SealedBlob.open(blob, key: key.symmetricKey, kind: .attachment, id: "3f2504e0-4f89-41d3-9a0c-0305e82c3301", revision: 0)
            == data)
}

@Test func attachmentCipherIDCaseDoesNotMatter() throws {
    let key = JournalKey.generate()
    let upper = try #require(UUID(uuidString: "3F2504E0-4F89-41D3-9A0C-0305E82C3301"))
    let lower = try #require(UUID(uuidString: "3f2504e0-4f89-41d3-9a0c-0305e82c3301"))
    let blob = try AttachmentCipher.seal(Data([1, 2, 3]), id: upper, key: key)
    #expect(try AttachmentCipher.open(blob, id: lower, key: key) == Data([1, 2, 3]))
    let blob2 = try AttachmentCipher.seal(Data([4]), id: lower, key: key)
    #expect(try AttachmentCipher.open(blob2, id: upper, key: key) == Data([4]))
}

@Test func attachmentCipherWrongIDFails() throws {
    let key = JournalKey.generate()
    let blob = try AttachmentCipher.seal(Data([1, 2, 3]), id: attachmentID, key: key)
    #expect(throws: CryptoFormatError.authenticationFailed) { try AttachmentCipher.open(blob, id: UUID(), key: key) }
    // An entry blob for the same id is not an attachment.
    let entry = try SealedBlob.seal(
        Data([1, 2, 3]), key: key.symmetricKey, keyVersion: key.keyVersion, kind: .entry,
        id: attachmentID.uuidString.lowercased(), revision: 0)
    #expect(throws: CryptoFormatError.authenticationFailed) { try AttachmentCipher.open(entry, id: attachmentID, key: key) }
}

@Test func attachmentCipherChecksKeyVersion() throws {
    let v1 = JournalKey.generate(keyVersion: 1)
    let v2 = try JournalKey(rawRepresentation: v1.rawRepresentation, keyVersion: 2)
    let blob = try AttachmentCipher.seal(Data([9]), id: attachmentID, key: v1)
    #expect(throws: CryptoFormatError.keyVersionMismatch(found: 1)) { try AttachmentCipher.open(blob, id: attachmentID, key: v2) }
}

@Test func attachmentCipherOpensVector() throws {
    let v = try #require(try Vectors.load().blobs.first { $0.name == "attachment" })
    let key = try JournalKey(rawRepresentation: v.key, keyVersion: v.keyVersion)
    let id = try #require(UUID(uuidString: v.id))
    #expect(try AttachmentCipher.open(v.expected, id: id, key: key) == v.plaintext)
}
