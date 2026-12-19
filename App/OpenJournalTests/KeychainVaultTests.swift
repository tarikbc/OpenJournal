import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

@Suite(.serialized)
struct KeychainVaultTests {
    @Test func keychainSecretsRoundTrip() throws {
        let vault = KeychainVault()
        try vault.removeAll()
        defer { try? vault.removeAll() }

        #expect(try vault.secret(.deviceToken) == nil)
        try vault.store("token-one", for: .deviceToken)
        #expect(try vault.secret(.deviceToken) == "token-one")
        try vault.store("token-two", for: .deviceToken)
        #expect(try vault.secret(.deviceToken) == "token-two")
        #expect(try vault.secret(.immichAPIKey) == nil)
        try vault.removeAll()
        #expect(try vault.secret(.deviceToken) == nil)
    }

    @Test func absentJournalKeyIsReportedWithoutPrompt() throws {
        let vault = KeychainVault()
        try vault.removeAll()
        #expect(vault.hasJournalKey() == false)
    }

    @Test func journalKeyDecodingChecksLength() throws {
        #expect(throws: KeyVaultError.self) { try KeychainVault.decodeJournalKey(Data(repeating: 1, count: 35)) }
        #expect(throws: KeyVaultError.self) { try KeychainVault.decodeJournalKey(Data(repeating: 1, count: 37)) }
        let key = JournalKeyFixture.make(version: 7)
        let decoded = try KeychainVault.decodeJournalKey(KeychainVault.encodeJournalKey(key))
        #expect(decoded.keyVersion == 7)
        #expect(decoded.rawRepresentation == key.rawRepresentation)
    }

    @Test func appConfigIsSetUp() throws {
        let suite = "KeychainVaultTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = AppConfig(defaults: defaults)
        let vault = MemoryVault()
        #expect(config.lockAfter == 60)
        #expect(config.isSetUp(vault: vault) == false)
        config.serverURL = URL(string: "https://j.example.com")
        try vault.store("t", for: .deviceToken)
        #expect(config.isSetUp(vault: vault) == false)
        try vault.storeJournalKey(.generate())
        #expect(config.isSetUp(vault: vault))
        config.lockAfter = 300
        #expect(AppConfig(defaults: defaults).lockAfter == 300)
    }
}

enum JournalKeyFixture {
    static func make(version: UInt32) -> JournalKey { .generate(keyVersion: version) }
}
