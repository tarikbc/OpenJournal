import Foundation
import Testing

@testable import OpenJournalCore

struct TemplateFileTests {
    private let templates = [
        JournalTemplate(id: UUID(), name: "Secret gratitude", body: "- \n\n**Hidden heading**\n- "),
        JournalTemplate(id: UUID(), name: "Empty", body: ""),
    ]

    @Test func sealAndOpen() throws {
        let key = JournalKey.generate()
        let data = try TemplateFile.seal(templates, key: key)
        #expect(try TemplateFile.open(data, key: key) == templates)
        #expect(data.range(of: Data("Secret gratitude".utf8)) == nil)
        #expect(data.range(of: Data("Hidden heading".utf8)) == nil)
        #expect(try SealedBlob.keyVersion(of: data) == key.keyVersion)
    }

    @Test func openFailsOnWrongKey() throws {
        let data = try TemplateFile.seal(templates, key: JournalKey.generate())
        #expect(throws: CryptoFormatError.authenticationFailed) {
            try TemplateFile.open(data, key: JournalKey.generate())
        }
    }

    @Test func openFailsOnCutFile() throws {
        let key = JournalKey.generate()
        let data = try TemplateFile.seal(templates, key: key)
        #expect(throws: (any Error).self) { try TemplateFile.open(data.prefix(20), key: key) }
    }

    @Test func openFailsOnUnknownVersion() throws {
        let key = JournalKey.generate()
        let json = Data(#"{"templates":[],"version":2}"#.utf8)
        let data = try SealedBlob.seal(
            json, key: key.symmetricKey, keyVersion: key.keyVersion, kind: .templates, id: "templates", revision: 0)
        #expect(throws: (any Error).self) { try TemplateFile.open(data, key: key) }
    }

    @Test func jsonShape() throws {
        let key = JournalKey.generate()
        let data = try TemplateFile.seal([], key: key)
        let json = try SealedBlob.open(
            data, key: key.symmetricKey, kind: .templates, id: "templates", revision: 0)
        #expect(String(decoding: json, as: UTF8.self) == #"{"templates":[],"version":1}"#)
    }

    @Test func builtInsAreThree() {
        let all = JournalTemplate.builtIns
        #expect(all.count == 3)
        #expect(all.map { $0.id.uuidString.lowercased() } == [
            "6f1c2a50-0001-4a8e-9c1d-000000000001", "6f1c2a50-0001-4a8e-9c1d-000000000002",
            "6f1c2a50-0001-4a8e-9c1d-000000000003",
        ])
        #expect(all.map(\.name) == ["Topics", "Topics + Highlight + Gratitude", "Morning pages"])
        #expect(all[0].body == "- ")
        #expect(all[1].body == "- \n\n**Highlight**\n\n\n**Grateful for**\n- ")
        #expect(all[2].body == "")
        #expect(JournalTemplate.topicsID == all[0].id)
    }
}
