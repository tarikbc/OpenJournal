import CryptoKit
import Foundation

/// The journal key wrapped with the recovery key. The server stores it as `{"keyVersion":1,"wrapped":"<base64>"}`.
public struct Keyring: Codable, Equatable, Sendable {
    public let keyVersion: UInt32
    public let wrapped: Data

    private static let blobID = "keyring"

    public init(keyVersion: UInt32, wrapped: Data) {
        self.keyVersion = keyVersion
        self.wrapped = wrapped
    }

    public static func wrap(_ key: JournalKey, with recovery: RecoveryKey) throws -> Keyring {
        try wrap(key, with: recovery, nonce: nil)
    }

    /// A fixed nonce is for test vectors only, so it is not public.
    static func wrap(_ key: JournalKey, with recovery: RecoveryKey, nonce: AES.GCM.Nonce?) throws -> Keyring {
        let blob = try SealedBlob.seal(
            key.rawRepresentation, key: recovery.wrapKey, keyVersion: key.keyVersion, kind: .keyring, id: blobID,
            revision: UInt64(key.keyVersion), nonce: nonce)
        return Keyring(keyVersion: key.keyVersion, wrapped: blob)
    }

    /// Throws `CryptoFormatError.authenticationFailed` for a wrong recovery key, for a blob header whose
    /// key version differs from `keyVersion`, and for a plaintext that is not 32 bytes.
    public func unwrap(with recovery: RecoveryKey) throws -> JournalKey {
        let plaintext = try SealedBlob.open(
            wrapped, key: recovery.wrapKey, kind: .keyring, id: Self.blobID, revision: UInt64(keyVersion))
        guard try SealedBlob.keyVersion(of: wrapped) == keyVersion, plaintext.count == 32 else {
            throw CryptoFormatError.authenticationFailed
        }
        return try JournalKey(rawRepresentation: plaintext, keyVersion: keyVersion)
    }
}
