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

    /// One wait for the next change: at once when the value already moved past what the caller saw, at the next
    /// `advance()` otherwise, or when the task is cancelled. No reader stays behind in any case.
    @Test func waitForChangeLeavesNothingBehind() async throws {
        let network = NetworkGeneration()
        let seen = network.value
        network.advance()
        await network.waitForChange(after: seen)
        #expect(network.watcherCount == 0)

        let current = network.value
        let waiting = Task { await network.waitForChange(after: current) }
        #expect(await Self.eventually { network.watcherCount == 1 })
        network.advance()
        await waiting.value
        #expect(network.watcherCount == 0)

        let cancelled = Task { await network.waitForChange(after: network.value) }
        #expect(await Self.eventually { network.watcherCount == 1 })
        cancelled.cancel()
        await cancelled.value
        #expect(network.watcherCount == 0)
        #expect(network.value == 2)
    }

    /// Polls `condition` for up to two seconds.
    private static func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }
}
