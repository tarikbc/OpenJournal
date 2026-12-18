import Foundation
import Testing

@testable import OpenJournalCore

struct NetworkGenerationTests {
    /// A reader hears every change made after it started, newest first when it falls behind, and stops being counted
    /// when its task ends.
    @Test func changesFollowAdvance() async throws {
        let network = NetworkGeneration()
        network.advance()
        let changes = network.changes()
        #expect(network.watcherCount == 1)
        var iterator = changes.makeAsyncIterator()

        network.advance()
        #expect(await iterator.next() == 2)
        // Two changes before the reader looks: it gets the newest.
        network.advance()
        network.advance()
        #expect(await iterator.next() == 4)
        #expect(network.value == 4)

        let reader = Task {
            var seen: [Int] = []
            for await value in network.changes() { seen.append(value) }
            return seen
        }
        while network.watcherCount < 2 { await Task.yield() }
        reader.cancel()
        _ = await reader.value
        while network.watcherCount > 1 { await Task.yield() }
        #expect(network.watcherCount == 1)
    }
}
