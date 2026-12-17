import Testing
import OpenJournalCore
@testable import OpenJournal

struct SmokeTests {
    @Test func appModuleImportsCore() {
        let key = JournalKey.generate()
        #expect(key.keyVersion == 1)
    }
}
