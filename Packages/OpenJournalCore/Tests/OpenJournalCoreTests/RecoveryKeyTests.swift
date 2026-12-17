import Foundation
import Testing

@testable import OpenJournalCore

private let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

@Test func displayTextShape() {
    let text = RecoveryKey.generate().displayText
    let groups = text.split(separator: "-", omittingEmptySubsequences: false)
    #expect(groups.count == 11)
    #expect(groups.allSatisfy { $0.count == 5 })
    #expect(text.filter { $0 != "-" }.count == 55)
    #expect(text.filter { $0 == "-" }.count == 10)
    #expect(text.allSatisfy { $0 == "-" || alphabet.contains($0) })
}

@Test func roundTripsThroughDisplayText() throws {
    let key = RecoveryKey.generate()
    #expect(key.rawRepresentation.count == 32)
    #expect(try RecoveryKey(parsing: key.displayText).rawRepresentation == key.rawRepresentation)
}

@Test func parsesHandTypedVariants() throws {
    // Bytes chosen so the text contains 0 and 1 symbols; all-zero bytes give many '0' symbols.
    let key = RecoveryKey.generate()
    let text = key.displayText
    let expected = key.rawRepresentation
    #expect(try RecoveryKey(parsing: text.lowercased()).rawRepresentation == expected)
    #expect(try RecoveryKey(parsing: text.replacingOccurrences(of: "-", with: " ")).rawRepresentation == expected)
    #expect(try RecoveryKey(parsing: text.replacingOccurrences(of: "-", with: "")).rawRepresentation == expected)
    #expect(try RecoveryKey(parsing: text.replacingOccurrences(of: "-", with: "\n")).rawRepresentation == expected)
    let confusable = text.replacingOccurrences(of: "0", with: "O").replacingOccurrences(of: "1", with: "I")
    #expect(try RecoveryKey(parsing: confusable).rawRepresentation == expected)
    let confusableL = text.replacingOccurrences(of: "1", with: "l")
    #expect(try RecoveryKey(parsing: confusableL).rawRepresentation == expected)
}

@Test func parsesConfusablesForKnownText() throws {
    // All-zero key: 34 bytes = 32 zero bytes + SHA-256 prefix, so the text starts with many zeros.
    let key = try RecoveryKey(rawRepresentation: Data(repeating: 0, count: 32))
    let text = key.displayText
    #expect(text.hasPrefix("00000-00000-00000-00000-00000-00000-00000-00000-00000-00000"))
    let typed = text.replacingOccurrences(of: "0", with: "O")
    #expect(try RecoveryKey(parsing: typed).rawRepresentation == key.rawRepresentation)
}

@Test func reportsTypoAsChecksumMismatch() throws {
    let text = RecoveryKey.generate().displayText
    var chars = Array(text)
    let index = 3
    let current = alphabet.firstIndex(of: chars[index])!
    chars[index] = alphabet[(current + 1) % 32]
    #expect(throws: RecoveryKeyError.checksumMismatch) { try RecoveryKey(parsing: String(chars)) }
}

@Test func rejectsWrongLength() {
    let text = RecoveryKey.generate().displayText
    #expect(throws: RecoveryKeyError.invalidLength) { try RecoveryKey(parsing: String(text.dropLast())) }
    #expect(throws: RecoveryKeyError.invalidLength) { try RecoveryKey(parsing: text + "0") }
    #expect(throws: RecoveryKeyError.invalidLength) { try RecoveryKey(parsing: "") }
}

@Test func rejectsUSymbol() {
    var chars = Array(RecoveryKey.generate().displayText)
    chars[0] = "U"
    #expect(throws: RecoveryKeyError.invalidCharacter("U")) { try RecoveryKey(parsing: String(chars)) }
}

@Test func rejectsNonZeroPaddingBits() throws {
    let text = RecoveryKey.generate().displayText
    var chars = Array(text)
    let last = alphabet.firstIndex(of: chars[chars.count - 1])!
    chars[chars.count - 1] = alphabet[(last & ~7) | 1]
    #expect(throws: RecoveryKeyError.checksumMismatch) { try RecoveryKey(parsing: String(chars)) }
}

@Test func doesNotPrintSecret() {
    let key = RecoveryKey.generate()
    let text = key.displayText.filter { $0 != "-" }
    #expect(!"\(key)".contains(text.prefix(10)))
    #expect(!String(reflecting: key).contains(text.prefix(10)))
    #expect(!String(describing: key).contains(text.prefix(10)))
    #expect("\(key)" == "RecoveryKey(redacted)")
}
