import CryptoKit
import Foundation
import Testing

@testable import OpenJournalCore

@Test func keyringMatchesGoVectors() throws {
    let vectors = try Vectors.load().keyrings
    #expect(vectors.map(\.keyVersion) == [1, 3])
    for v in vectors { try checkKeyringVector(v) }
}

private func checkKeyringVector(_ v: Vectors.Keyring) throws {
    let recovery = try RecoveryKey(rawRepresentation: v.recovery)
    let journalKey = try JournalKey(rawRepresentation: v.journalKey, keyVersion: v.keyVersion)
    let keyring = try Keyring.wrap(journalKey, with: recovery, nonce: try AES.GCM.Nonce(data: v.nonce))
    #expect(keyring.wrapped == v.expected)
    #expect(keyring.keyVersion == v.keyVersion)
    let opened = try Keyring(keyVersion: v.keyVersion, wrapped: v.expected).unwrap(with: recovery)
    #expect(opened.rawRepresentation == v.journalKey)
    #expect(opened.keyVersion == v.keyVersion)
}

@Test func wrapUnwrapRoundTrip() throws {
    let recovery = RecoveryKey.generate()
    let key = JournalKey.generate()
    let a = try Keyring.wrap(key, with: recovery)
    let b = try Keyring.wrap(key, with: recovery)
    #expect(a.wrapped != b.wrapped)  // fresh random nonce
    #expect(try a.unwrap(with: recovery).rawRepresentation == key.rawRepresentation)
}

@Test func versionThreeKeyRoundTrips() throws {
    let recovery = RecoveryKey.generate()
    let key = JournalKey.generate(keyVersion: 3)
    let keyring = try Keyring.wrap(key, with: recovery)
    #expect(keyring.keyVersion == 3)
    #expect(try SealedBlob.keyVersion(of: keyring.wrapped) == 3)
    let opened = try keyring.unwrap(with: recovery)
    #expect(opened.keyVersion == 3)
    #expect(opened.rawRepresentation == key.rawRepresentation)
}

@Test func unwrapWithOtherRecoveryKeyFails() throws {
    let keyring = try Keyring.wrap(JournalKey.generate(), with: RecoveryKey.generate())
    #expect(throws: CryptoFormatError.authenticationFailed) { try keyring.unwrap(with: RecoveryKey.generate()) }
}

@Test func unwrapRejectsKeyVersionFieldMismatch() throws {
    let recovery = RecoveryKey.generate()
    let keyring = try Keyring.wrap(JournalKey.generate(keyVersion: 2), with: recovery)
    let tampered = Keyring(keyVersion: 3, wrapped: keyring.wrapped)
    #expect(throws: CryptoFormatError.authenticationFailed) { try tampered.unwrap(with: recovery) }
}

@Test func unwrapRejectsWrongPlaintextLength() throws {
    let recovery = RecoveryKey.generate()
    let blob = try SealedBlob.seal(
        Data(repeating: 7, count: 31), key: recovery.wrapKey, keyVersion: 1, kind: .keyring, id: "keyring", revision: 1)
    #expect(throws: CryptoFormatError.authenticationFailed) {
        try Keyring(keyVersion: 1, wrapped: blob).unwrap(with: recovery)
    }
}

@Test func keyringJSONShape() throws {
    let keyring = Keyring(keyVersion: 1, wrapped: Data([1, 2, 3]))
    let json = String(decoding: try JournalJSON.encode(keyring), as: UTF8.self)
    #expect(json == #"{"keyVersion":1,"wrapped":"AQID"}"#)
    let back = try JournalJSON.decode(Keyring.self, from: Data(json.utf8))
    #expect(back.keyVersion == 1 && back.wrapped == Data([1, 2, 3]))
}
