import CryptoKit
import Foundation
import Testing

@testable import OpenJournalCore

private let blobID = "6f1c2c1e-6a7b-4c58-9a51-1f8f0a3b9d10"
private let testKey = SymmetricKey(data: Data((0..<32).map { UInt8($0) }))

@Test func matchesGoVectors() throws {
    let v = try Vectors.load()
    #expect(v.blobs.count == 3)
    for e in v.blobs {
        let blob = try SealedBlob.seal(
            e.plaintext, key: SymmetricKey(data: e.key), keyVersion: e.keyVersion, kind: e.kind, id: e.id,
            revision: e.revision, nonce: try AES.GCM.Nonce(data: e.nonce))
        #expect(blob == e.expected)
        let opened = try SealedBlob.open(
            e.expected, key: SymmetricKey(data: e.key), kind: e.kind, id: e.id, revision: e.revision)
        #expect(opened == e.plaintext)
        #expect(try SealedBlob.keyVersion(of: e.expected) == e.keyVersion)
    }
}

@Test func keyringVectorHeaderIsReadable() throws {
    let v = try Vectors.load()
    for keyring in v.keyrings {
        #expect(try SealedBlob.keyVersion(of: keyring.expected) == keyring.keyVersion)
    }
}

@Test func wrongRevisionFails() throws {
    let blob = try SealedBlob.seal(Data("x".utf8), key: testKey, keyVersion: 1, kind: .entry, id: blobID, revision: 3)
    #expect(throws: CryptoFormatError.authenticationFailed) {
        try SealedBlob.open(blob, key: testKey, kind: .entry, id: blobID, revision: 2)
    }
}

@Test func swappedIDFails() throws {
    let blob = try SealedBlob.seal(Data("x".utf8), key: testKey, keyVersion: 1, kind: .entry, id: blobID, revision: 3)
    #expect(throws: CryptoFormatError.authenticationFailed) {
        try SealedBlob.open(
            blob, key: testKey, kind: .entry, id: "00000000-0000-4000-8000-000000000000", revision: 3)
    }
}

@Test func wrongKindFails() throws {
    let blob = try SealedBlob.seal(Data("x".utf8), key: testKey, keyVersion: 1, kind: .entry, id: blobID, revision: 3)
    #expect(throws: CryptoFormatError.authenticationFailed) {
        try SealedBlob.open(blob, key: testKey, kind: .attachment, id: blobID, revision: 3)
    }
}

@Test func flippedByteFails() throws {
    var blob = try SealedBlob.seal(Data("hello".utf8), key: testKey, keyVersion: 1, kind: .entry, id: blobID, revision: 1)
    blob[7 + 12] ^= 0x01
    #expect(throws: CryptoFormatError.authenticationFailed) {
        try SealedBlob.open(blob, key: testKey, kind: .entry, id: blobID, revision: 1)
    }
}

@Test func flippedKeyVersionHeaderFails() throws {
    var blob = try SealedBlob.seal(Data("hello".utf8), key: testKey, keyVersion: 1, kind: .entry, id: blobID, revision: 1)
    blob[6] = 2
    #expect(throws: CryptoFormatError.authenticationFailed) {
        try SealedBlob.open(blob, key: testKey, kind: .entry, id: blobID, revision: 1)
    }
}

@Test func wrongKeyFails() throws {
    let blob = try SealedBlob.seal(Data("x".utf8), key: testKey, keyVersion: 1, kind: .entry, id: blobID, revision: 1)
    #expect(throws: CryptoFormatError.authenticationFailed) {
        try SealedBlob.open(blob, key: SymmetricKey(size: .bits256), kind: .entry, id: blobID, revision: 1)
    }
}

@Test func headerChecks() throws {
    let good = try SealedBlob.seal(Data("x".utf8), key: testKey, keyVersion: 7, kind: .entry, id: blobID, revision: 1)
    #expect(try SealedBlob.keyVersion(of: good) == 7)

    var badMagic = good
    badMagic[0] = 0x58
    badMagic[1] = 0x58
    #expect(throws: CryptoFormatError.badMagic) {
        try SealedBlob.open(badMagic, key: testKey, kind: .entry, id: blobID, revision: 1)
    }

    var badVersion = good
    badVersion[2] = 0x02
    #expect(throws: CryptoFormatError.unsupportedVersion) {
        try SealedBlob.open(badVersion, key: testKey, kind: .entry, id: blobID, revision: 1)
    }

    #expect(throws: CryptoFormatError.truncated) {
        try SealedBlob.open(Data(good.prefix(10)), key: testKey, kind: .entry, id: blobID, revision: 1)
    }
    // 7 + 12 + 16 - 1 bytes is still truncated; exactly 35 bytes (empty plaintext) is valid.
    #expect(throws: CryptoFormatError.truncated) {
        try SealedBlob.open(Data(good.prefix(34)), key: testKey, kind: .entry, id: blobID, revision: 1)
    }
    #expect(throws: CryptoFormatError.truncated) { try SealedBlob.keyVersion(of: Data(good.prefix(6))) }
    #expect(throws: CryptoFormatError.truncated) { try SealedBlob.keyVersion(of: Data(good.prefix(34))) }
}

@Test func emptyPlaintextRoundTrips() throws {
    let blob = try SealedBlob.seal(Data(), key: testKey, keyVersion: 1, kind: .attachment, id: blobID, revision: 0)
    #expect(blob.count == 35)
    #expect(try SealedBlob.open(blob, key: testKey, kind: .attachment, id: blobID, revision: 0) == Data())
}

@Test func nonceIsFreshEachSeal() throws {
    let plain = Data("same".utf8)
    let a = try SealedBlob.seal(plain, key: testKey, keyVersion: 1, kind: .entry, id: blobID, revision: 1)
    let b = try SealedBlob.seal(plain, key: testKey, keyVersion: 1, kind: .entry, id: blobID, revision: 1)
    #expect(a != b)
    #expect(try SealedBlob.open(a, key: testKey, kind: .entry, id: blobID, revision: 1) == plain)
    #expect(try SealedBlob.open(b, key: testKey, kind: .entry, id: blobID, revision: 1) == plain)
}

@Test func journalKeyValidation() throws {
    let raw = Data((0..<32).map { UInt8($0) })
    let key = try JournalKey(rawRepresentation: raw, keyVersion: 4)
    #expect(key.rawRepresentation == raw)
    #expect(key.keyVersion == 4)
    #expect(key.symmetricKey.withUnsafeBytes { Data($0) } == raw)
    #expect(throws: JournalKeyError.invalidLength(31)) {
        try JournalKey(rawRepresentation: Data(count: 31), keyVersion: 1)
    }
    #expect(throws: JournalKeyError.invalidLength(33)) {
        try JournalKey(rawRepresentation: Data(count: 33), keyVersion: 1)
    }
    #expect(throws: JournalKeyError.invalidKeyVersion) { try JournalKey(rawRepresentation: raw, keyVersion: 0) }
    let generated = JournalKey.generate()
    #expect(generated.keyVersion == 1)
    #expect(generated.rawRepresentation.count == 32)
    #expect(generated.rawRepresentation != JournalKey.generate().rawRepresentation)
}

@Test func shortKeyIsRejected() throws {
    let short = SymmetricKey(data: Data(count: 16))
    #expect(throws: CryptoFormatError.invalidKeySize) {
        try SealedBlob.seal(Data("x".utf8), key: short, keyVersion: 1, kind: .entry, id: blobID, revision: 1)
    }
    let blob = try SealedBlob.seal(Data("x".utf8), key: testKey, keyVersion: 1, kind: .entry, id: blobID, revision: 1)
    #expect(throws: CryptoFormatError.invalidKeySize) {
        try SealedBlob.open(blob, key: short, kind: .entry, id: blobID, revision: 1)
    }
}

@Test func badNonceLengthIsRejected() throws {
    let nonce = try AES.GCM.Nonce(data: Data(count: 16))
    #expect(throws: CryptoFormatError.invalidNonce) {
        try SealedBlob.seal(
            Data("x".utf8), key: testKey, keyVersion: 1, kind: .entry, id: blobID, revision: 1, nonce: nonce)
    }
}
