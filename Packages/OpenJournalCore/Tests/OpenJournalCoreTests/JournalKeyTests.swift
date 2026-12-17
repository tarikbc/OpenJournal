import Foundation
import Testing

@testable import OpenJournalCore

@Test func journalKeyDumpDoesNotShowKey() throws {
    // Every key byte is 0xA7: decimal 167, hex a7, base64 "p6en".
    let key = try JournalKey(rawRepresentation: Data(repeating: 0xA7, count: 32), keyVersion: 3)
    var output = ""
    dump(key, to: &output)
    #expect(Mirror(reflecting: key).children.isEmpty)
    for secret in ["rawRepresentation", "bytes", "167", "a7", "A7", "p6en"] {
        #expect(!output.contains(secret), "dump shows \(secret)")
    }
    #expect("\(key)" == "JournalKey(version: 3, redacted)")
    #expect(String(describing: key) == "JournalKey(version: 3, redacted)")
    #expect(String(reflecting: key) == "JournalKey(version: 3, redacted)")
}
