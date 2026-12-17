import Foundation

/// Seals and opens entry payloads. The AAD id is the lowercase UUID string.
public enum EntryCipher {
    public static func seal(_ payload: EntryPayload, id: UUID, revision: UInt64, key: JournalKey) throws -> Data {
        guard payloadID(payload) == id else { throw CryptoFormatError.payloadIDMismatch }
        return try SealedBlob.seal(
            JournalJSON.encode(payload), key: key.symmetricKey, keyVersion: key.keyVersion, kind: .entry,
            id: aadID(id), revision: revision)
    }

    public static func open(_ blob: Data, id: UUID, revision: UInt64, key: JournalKey) throws -> EntryPayload {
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
