import CryptoKit
import Foundation

public enum RecoveryKeyError: Error, Equatable, Sendable {
    case invalidCharacter(Character)
    case invalidLength
    case checksumMismatch
}

/// The 32-byte recovery secret the owner writes down (see spec/FORMAT.md, "Recovery key text").
/// It never prints its secret: `displayText` is the only way to get the text.
public struct RecoveryKey: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let rawRepresentation: Data

    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let keyLength = 32
    private static let checksumLength = 2
    private static let symbolCount = 55  // ceil(34 * 8 / 5)

    public static func generate() -> RecoveryKey {
        let raw = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        // A fresh 32-byte key cannot fail validation.
        return try! RecoveryKey(rawRepresentation: raw)
    }

    public init(rawRepresentation: Data) throws {
        guard rawRepresentation.count == Self.keyLength else { throw CryptoFormatError.invalidKeySize }
        self.rawRepresentation = rawRepresentation
    }

    /// Parses hand-typed text. Case, spaces, dashes and newlines are ignored; `O` reads as `0`, and `I` and `L` read as `1`.
    public init(parsing text: String) throws {
        var values: [UInt8] = []
        for character in text.uppercased() {
            if character.isWhitespace || character == "-" { continue }
            let mapped: Character
            switch character {
            case "O": mapped = "0"
            case "I", "L": mapped = "1"
            default: mapped = character
            }
            guard let index = Self.alphabet.firstIndex(of: mapped) else {
                throw RecoveryKeyError.invalidCharacter(character)
            }
            values.append(UInt8(index))
        }
        guard values.count == Self.symbolCount else { throw RecoveryKeyError.invalidLength }

        var bytes = Data()
        var buffer = 0
        var bits = 0
        for value in values {
            buffer = (buffer << 5) | Int(value)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> bits) & 0xFF))
                buffer &= (1 << bits) - 1
            }
        }
        // 275 bits: 272 data bits and 3 padding bits, which must be zero so one key has one text.
        guard buffer == 0 else { throw RecoveryKeyError.checksumMismatch }
        let key = bytes.prefix(Self.keyLength)
        guard bytes.suffix(Self.checksumLength) == Self.checksum(of: Data(key)) else {
            throw RecoveryKeyError.checksumMismatch
        }
        try self.init(rawRepresentation: Data(key))
    }

    public var displayText: String {
        let data = rawRepresentation + Self.checksum(of: rawRepresentation)
        var symbols: [Character] = []
        var buffer = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                symbols.append(Self.alphabet[(buffer >> bits) & 0x1F])
                buffer &= (1 << bits) - 1
            }
        }
        if bits > 0 { symbols.append(Self.alphabet[(buffer << (5 - bits)) & 0x1F]) }
        return stride(from: 0, to: symbols.count, by: 5)
            .map { String(symbols[$0..<min($0 + 5, symbols.count)]) }
            .joined(separator: "-")
    }

    /// HKDF key that wraps the journal key (see spec/FORMAT.md, "Recovery wrap key").
    var wrapKey: SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: rawRepresentation),
            salt: Data("openjournal-recovery-v1".utf8),
            info: Data("keyring-wrap".utf8),
            outputByteCount: 32)
    }

    public var customMirror: Mirror { Mirror(self, children: []) }
    public var description: String { "RecoveryKey(redacted)" }
    public var debugDescription: String { "RecoveryKey(redacted)" }

    /// CRC-16/CCITT-FALSE (poly 0x1021, init 0xFFFF, no reflection, xorout 0). Any CRC-16 detects every
    /// burst error of 16 bits or fewer, so a single changed symbol or a swap of two neighbours is always caught.
    static func crc16(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 { crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
        }
        return crc
    }

    private static func checksum(of key: Data) -> Data {
        let crc = crc16(key)
        return Data([UInt8(crc >> 8), UInt8(crc & 0xFF)])
    }
}
