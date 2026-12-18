import Foundation
import Testing
import OpenJournalCore
@testable import OpenJournal

@MainActor
struct NetworkMonitorTests {
    @MainActor private final class Counter { var value = 0 }

    /// Every path update drops the home choice at once; the proof and the sync wait until the network settles.
    @Test func bumpsAtOnceAndSettlesOnce() async throws {
        let generation = NetworkGeneration()
        let settled = Counter()
        let debouncer = NetworkChangeDebouncer(generation: generation, delay: .milliseconds(50)) { settled.value += 1 }
        debouncer.pathChanged()
        debouncer.pathChanged()
        debouncer.pathChanged()
        #expect(generation.value == 3)
        #expect(settled.value == 0)
        for _ in 0..<200 where settled.value == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(settled.value == 1)
        #expect(NetworkMonitor.settleDelay == .seconds(2))
    }
}
