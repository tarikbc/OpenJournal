import Foundation
import JournalImport
import Testing

@Suite struct SecretsTests {
    /// Writes to the login Keychain under a service of its own, and always deletes it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil))
    func keychainRoundTripAndDelete() throws {
        let store = KeychainSecretStore()
        let service = "openjournal-migrate-test-\(UUID().uuidString)"
        defer {
            try? store.delete(service: service, account: "https://journal.test")
            try? store.delete(service: service, account: "other")
        }

        #expect(try store.read(service: service, account: "https://journal.test") == nil)
        #expect(try store.read(service: service, account: nil) == nil)

        try store.write("token-1", service: service, account: "https://journal.test")
        #expect(try store.read(service: service, account: "https://journal.test") == "token-1")
        // Without an account: the first item of the service.
        #expect(try store.read(service: service, account: nil) == "token-1")
        #expect(try store.read(service: service, account: "other") == nil)

        // A second write replaces the value.
        try store.write("token-2", service: service, account: "https://journal.test")
        #expect(try store.read(service: service, account: "https://journal.test") == "token-2")

        try store.delete(service: service, account: "https://journal.test")
        #expect(try store.read(service: service, account: "https://journal.test") == nil)
        // Deleting what is not there is not an error.
        try store.delete(service: service, account: "https://journal.test")
    }

    @Test func memoryStoreActsAsTheKeychain() throws {
        let store = MemorySecretStore()
        #expect(try store.read(service: "s", account: nil) == nil)
        try store.write("b", service: "s", account: "2")
        try store.write("a", service: "s", account: "1")
        #expect(try store.read(service: "s", account: "1") == "a")
        #expect(try store.read(service: "s", account: nil) != nil)
        try store.delete(service: "s", account: "1")
        try store.delete(service: "s", account: "1")
        #expect(try store.read(service: "s", account: "1") == nil)
    }

    @Test func secretErrorsHoldOnlyAStatus() {
        let message = ImportMessages.message(for: SecretStoreError.keychain(-25293))
        #expect(message.contains("-25293"))
        #expect(message.contains("Keychain"))
    }
}
