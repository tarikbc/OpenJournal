import CryptoKit
import Foundation

public enum BlobKind: String, Sendable {
    case entry, attachment, keyring, templates
}

public enum CryptoFormatError: Error, Equatable, Sendable {
    case badMagic
    case unsupportedVersion
    case truncated
    case authenticationFailed
    case payloadIDMismatch
    case invalidKeySize
    case invalidNonce
    /// The blob header names another key version than the key given to open it.
    case keyVersionMismatch(found: UInt32)
}

/// The sealed blob format of spec/FORMAT.md section 1:
/// `"OJ" | 0x01 | key version (UInt32 BE) | nonce(12) | ciphertext | tag(16)`.
public enum SealedBlob {
    private static let headerLength = 7
    private static let nonceLength = 12
    private static let tagLength = 16

    public static func seal(
        _ plaintext: Data, key: SymmetricKey, keyVersion: UInt32, kind: BlobKind, id: String, revision: UInt64
    ) throws -> Data {
        try seal(plaintext, key: key, keyVersion: keyVersion, kind: kind, id: id, revision: revision, nonce: nil)
    }

    /// A fixed nonce is for test vectors only, so it is not public.
    static func seal(
        _ plaintext: Data, key: SymmetricKey, keyVersion: UInt32, kind: BlobKind, id: String, revision: UInt64,
        nonce: AES.GCM.Nonce?
    ) throws -> Data {
        guard key.bitCount == 256 else { throw CryptoFormatError.invalidKeySize }
        if let nonce, nonce.withUnsafeBytes({ $0.count }) != nonceLength { throw CryptoFormatError.invalidNonce }
        var header = Data([0x4F, 0x4A, 0x01])
        withUnsafeBytes(of: keyVersion.bigEndian) { header.append(contentsOf: $0) }
        do {
            let box = try AES.GCM.seal(
                plaintext, using: key, nonce: nonce,
                authenticating: aad(header: header, kind: kind, id: id, revision: revision))
            // `combined` is nil only for a nonce that is not 12 bytes, which is rejected above.
            guard let combined = box.combined else { throw CryptoFormatError.invalidNonce }
            return header + combined
        } catch let error as CryptoFormatError {
            throw error
        } catch {
            throw CryptoFormatError.authenticationFailed
        }
    }

    public static func open(_ blob: Data, key: SymmetricKey, kind: BlobKind, id: String, revision: UInt64) throws -> Data {
        guard key.bitCount == 256 else { throw CryptoFormatError.invalidKeySize }
        let header = try checkedHeader(of: blob)
        do {
            let box = try AES.GCM.SealedBox(combined: blob.dropFirst(headerLength))
            return try AES.GCM.open(box, using: key, authenticating: aad(header: header, kind: kind, id: id, revision: revision))
        } catch {
            throw CryptoFormatError.authenticationFailed
        }
    }

    /// Reads the key version from the header after checking magic and format version.
    public static func keyVersion(of blob: Data) throws -> UInt32 {
        let header = try checkedHeader(of: blob)
        return header.dropFirst(3).reduce(0) { $0 << 8 | UInt32($1) }
    }

    private static func checkedHeader(of blob: Data) throws -> Data {
        guard blob.count >= headerLength + nonceLength + tagLength else { throw CryptoFormatError.truncated }
        let header = Data(blob.prefix(headerLength))
        guard header[0] == 0x4F, header[1] == 0x4A else { throw CryptoFormatError.badMagic }
        guard header[2] == 0x01 else { throw CryptoFormatError.unsupportedVersion }
        return header
    }

    private static func aad(header: Data, kind: BlobKind, id: String, revision: UInt64) -> Data {
        header + Data("openjournal/v1/\(kind.rawValue)/\(id)/\(revision)".utf8)
    }
}
