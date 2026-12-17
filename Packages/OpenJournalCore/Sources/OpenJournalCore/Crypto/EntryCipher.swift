import Foundation

/// Seals and opens entry payloads. The AAD id is the lowercase UUID string.
public enum EntryCipher {
    public static func seal(_ payload: EntryPayload, id: UUID, revision: UInt64, key: JournalKey) throws -> Data {
        guard payloadID(payload) == id else { throw CryptoFormatError.payloadIDMismatch }
        return try SealedBlob.seal(
            JournalJSON.encode(payload), key: key.symmetricKey, keyVersion: key.keyVersion, kind: .entry,
            id: aadID(id), revision: revision)
    }

    /// Throws `CryptoFormatError.keyVersionMismatch` before decrypting if the blob header names another key version.
    public static func open(_ blob: Data, id: UUID, revision: UInt64, key: JournalKey) throws -> EntryPayload {
        try checkKeyVersion(of: blob, key: key)
        let json = try SealedBlob.open(blob, key: key.symmetricKey, kind: .entry, id: aadID(id), revision: revision)
        let payload = try JournalJSON.decode(EntryPayload.self, from: json)
        guard payloadID(payload) == id else { throw CryptoFormatError.payloadIDMismatch }
        return payload
    }

    private static func payloadID(_ payload: EntryPayload) -> UUID {
        switch payload {
        case .entry(let entry): entry.id
        case .deleted(let id, _): id
        }
    }

    private static func aadID(_ id: UUID) -> String { id.uuidString.lowercased() }
}

/// Checks the blob header (format errors first), then that its key version is the version of `key`.
func checkKeyVersion(of blob: Data, key: JournalKey) throws {
    let found = try SealedBlob.keyVersion(of: blob)
    guard found == key.keyVersion else { throw CryptoFormatError.keyVersionMismatch(found: found) }
}
