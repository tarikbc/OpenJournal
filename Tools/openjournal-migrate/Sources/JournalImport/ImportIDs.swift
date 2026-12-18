import CryptoKit
import Foundation
import OpenJournalCore

/// The ids of imported entries and attachments, derived from the journal key (plan Decision 4).
///
/// The id key is HKDF-SHA256 of the journal key bytes (no salt, info `openjournal-import-id`,
/// 32 bytes). An id is the first 16 bytes of HMAC-SHA256 with that key over the UTF-8 of the NFC
/// form of `entry|<entry file>` or `attachment|<entry file>|<asset id>`, with the UUID version
/// nibble set to 8 and the variant bits to `10` (RFC 9562). So the same export always gives the
/// same ids in the same journal: a lost state file or a crash can never make a duplicate, and the
/// server cannot guess an id from a date or a file name. NFC: a copy or a new extraction of the
/// export can write a file name in another Unicode normal form (the real export has NFD names);
/// the id must not change with it.
///
/// It never prints its key: `description`, `debugDescription` and `dump` show only
/// "ImportIDs(redacted)".
public struct ImportIDs: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    private let idKey: SymmetricKey

    public init(key: JournalKey) {
        idKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key.symmetricKey, info: Data("openjournal-import-id".utf8), outputByteCount: 32)
    }

    /// The id of the entry made from the export entry file `sourceFile` (for example
    /// `Entries/2026-03-02_River_walk.html`).
    public func entryID(sourceFile: String) -> UUID {
        id(for: "entry|" + sourceFile)
    }

    /// The id of the attachment made from the asset `assetId` (the grid item id) of `entryFile`.
    public func attachmentID(entryFile: String, assetId: String) -> UUID {
        id(for: "attachment|" + entryFile + "|" + assetId)
    }

    private func id(for text: String) -> UUID {
        let input = Data(ImportIDs.nfc(text).utf8)
        var bytes = Array(HMAC<SHA256>.authenticationCode(for: input, using: idKey).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9],
                bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
            ))
    }

    /// The NFC form (canonical composition) of `text`: the form of every name the import writes
    /// into an entry or hashes into an id.
    public static func nfc(_ text: String) -> String { text.precomposedStringWithCanonicalMapping }

    public var description: String { "ImportIDs(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// The change hash of an imported entry (plan Decision 5): SHA-256, as lowercase hex, of
/// `JournalJSON.encode(.entry(e))`, where `e` is the entry with its `id` and every attachment `id`
/// set to the all-zero UUID and `updatedAt` set to `createdAt`.
///
/// It does not depend on the journal key: the same export gives the same hash in a dry run (a
/// throwaway key), in a commit run and for a decrypted server copy. Its input is the content of
/// the entry (the `source` holds the entry file), so equal hashes mean an equal entry.
public enum ImportHash {
    private static let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Throws only when the entry cannot be encoded (a date out of range).
    public static func of(_ entry: Entry) throws -> String {
        var normal = entry
        normal.id = zero
        normal.updatedAt = entry.createdAt
        normal.attachments = entry.attachments.map {
            AttachmentRef(id: zero, kind: $0.kind, fileName: $0.fileName, byteCount: $0.byteCount)
        }
        let digest = SHA256.hash(data: try JournalJSON.encode(EntryPayload.entry(normal)))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
