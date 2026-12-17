import Foundation

/// Seals and opens attachment bytes. Kind `attachment`, the lowercase UUID string as id, and revision 0.
public enum AttachmentCipher {
    public static func seal(_ data: Data, id: UUID, key: JournalKey) throws -> Data {
        try SealedBlob.seal(
            data, key: key.symmetricKey, keyVersion: key.keyVersion, kind: .attachment, id: aadID(id), revision: 0)
    }

    /// Throws `CryptoFormatError.keyVersionMismatch` before decrypting if the blob header names another key version.
    public static func open(_ blob: Data, id: UUID, key: JournalKey) throws -> Data {
        try checkKeyVersion(of: blob, key: key)
        return try SealedBlob.open(blob, key: key.symmetricKey, kind: .attachment, id: aadID(id), revision: 0)
    }

    private static func aadID(_ id: UUID) -> String { id.uuidString.lowercased() }
}
