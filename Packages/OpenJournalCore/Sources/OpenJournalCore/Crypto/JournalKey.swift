import CryptoKit
import Foundation

/// The 256-bit journal key and its version. The version goes into every sealed blob header.
/// It never prints its key bytes: `description`, `debugDescription` and `dump` show only the version.
public struct JournalKey: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let rawRepresentation: Data
    public let keyVersion: UInt32

    public init(rawRepresentation: Data, keyVersion: UInt32) throws {
        guard rawRepresentation.count == 32 else { throw JournalKeyError.invalidLength(rawRepresentation.count) }
        guard keyVersion >= 1 else { throw JournalKeyError.invalidKeyVersion }
        self.rawRepresentation = rawRepresentation
        self.keyVersion = keyVersion
    }

    public static func generate(keyVersion: UInt32 = 1) -> JournalKey {
        let raw = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        precondition(keyVersion >= 1, "JournalKey key version must be at least 1")
        // A fresh 32-byte key and a version of at least 1 cannot fail validation.
        return try! JournalKey(rawRepresentation: raw, keyVersion: keyVersion)
    }

    public var symmetricKey: SymmetricKey { SymmetricKey(data: rawRepresentation) }

    public var customMirror: Mirror { Mirror(self, children: []) }
    public var description: String { "JournalKey(version: \(keyVersion), redacted)" }
    public var debugDescription: String { description }
}

public enum JournalKeyError: Error, Equatable, Sendable {
    case invalidLength(Int)
    case invalidKeyVersion
}
