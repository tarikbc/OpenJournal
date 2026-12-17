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

@Test func crc16CheckValue() {
    #expect(RecoveryKey.crc16(Data("123456789".utf8)) == 0x29B1)
}

@Test func matchesGoVector() throws {
    let v = try Vectors.load().recovery
    let key = try RecoveryKey(rawRepresentation: v.bytes)
    #expect(key.displayText == v.text)
    #expect(try RecoveryKey(parsing: v.text).rawRepresentation == v.bytes)
}

@Test func parsesHandTypedVariants() throws {
    let v = try Vectors.load().recovery
    let text = v.text
    #expect(text.contains("1") && text.contains("0"))  // the I/L/O substitutions below must change something
    func parses(_ typed: String) throws -> Bool { try RecoveryKey(parsing: typed).rawRepresentation == v.bytes }
    #expect(try parses(text.lowercased()))
    #expect(try parses(text.replacingOccurrences(of: "-", with: " ")))
    #expect(try parses(text.replacingOccurrences(of: "-", with: "")))
    #expect(try parses(text.replacingOccurrences(of: "-", with: "\n")))
    #expect(try parses(text.replacingOccurrences(of: "-", with: "\r\n")))
    #expect(try parses(text.replacingOccurrences(of: "-", with: "\u{00A0}")))
    #expect(try parses(text.replacingOccurrences(of: "-", with: "\u{2028}")))
    #expect(try parses("  " + text + "\r\n"))
    #expect(try parses(text.replacingOccurrences(of: "0", with: "O")))
    #expect(try parses(text.replacingOccurrences(of: "0", with: "o")))
    #expect(try parses(text.replacingOccurrences(of: "1", with: "I")))
    #expect(try parses(text.replacingOccurrences(of: "1", with: "l")))
    #expect(try parses(text.replacingOccurrences(of: "1", with: "L")))
}

@Test func reportsTypoAsChecksumMismatch() throws {
    var chars = Array(try Vectors.load().recovery.text)
    chars[3] = chars[3] == "A" ? "B" : "A"
    #expect(throws: RecoveryKeyError.checksumMismatch) { try RecoveryKey(parsing: String(chars)) }
}

@Test func everySingleSubstitutionIsATypo() throws {
    let text = try Vectors.load().recovery.text
    let symbols = Array(text.filter { $0 != "-" })
    #expect(symbols.count == 55)
    for position in symbols.indices {
        for replacement in alphabet where replacement != symbols[position] {
            var changed = symbols
            changed[position] = replacement
            #expect(throws: RecoveryKeyError.checksumMismatch) { try RecoveryKey(parsing: String(changed)) }
        }
    }
}

@Test func everyAdjacentTranspositionIsATypo() throws {
    let symbols = Array(try Vectors.load().recovery.text.filter { $0 != "-" })
    for i in 0..<(symbols.count - 1) where symbols[i] != symbols[i + 1] {
        var changed = symbols
        changed.swapAt(i, i + 1)
        #expect(throws: RecoveryKeyError.checksumMismatch) { try RecoveryKey(parsing: String(changed)) }
    }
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

@Test func dumpDoesNotShowSecret() throws {
    let v = try Vectors.load().recovery
    let key = try RecoveryKey(rawRepresentation: v.bytes)
    var output = ""
    dump(key, to: &output)
    #expect(Mirror(reflecting: key).children.isEmpty)
    #expect(!output.contains("rawRepresentation"))
    #expect(!output.contains("bytes"))
    for group in v.text.split(separator: "-") { #expect(!output.contains(group)) }
}

@Test func doesNotPrintSecret() {
    let key = RecoveryKey.generate()
    let text = key.displayText.filter { $0 != "-" }
    #expect(!"\(key)".contains(text.prefix(10)))
    #expect(!String(reflecting: key).contains(text.prefix(10)))
    #expect(!String(describing: key).contains(text.prefix(10)))
    #expect("\(key)" == "RecoveryKey(redacted)")
}
