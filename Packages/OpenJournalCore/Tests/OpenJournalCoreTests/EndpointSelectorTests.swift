import Foundation
import Testing

@testable import OpenJournalCore

/// A clock that moves only when a test moves it.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now

    var now: ContinuousClock.Instant { lock.withLock { instant } }

    func advance(_ duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
}

/// A home-address probe whose answer and timing the test controls.
actor FakeProbe {
    private(set) var calls: [URL] = []
    private var answer: Bool
    private var scripted: [Bool] = []
    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(answer: Bool) { self.answer = answer }

    func setAnswer(_ answer: Bool) { self.answer = answer }

    /// The next probes answer these, in order, then `answer` again. A probe's answer is fixed when it starts.
    func script(_ answers: [Bool]) { scripted = answers }

    /// Probes started after this wait for `release()`.
    func hold() { isHeld = true }

    func release() {
        isHeld = false
        waiters.forEach { $0.resume() }
        waiters = []
    }

    func probe(_ url: URL) async -> Bool {
        calls.append(url)
        let result = scripted.isEmpty ? answer : scripted.removeFirst()
        if isHeld { await withCheckedContinuation { waiters.append($0) } }
        return result
    }

    /// Waits (briefly) until at least `count` probes started.
    func waitForCalls(_ count: Int) async throws {
        for _ in 0..<1000 where calls.count < count { try await Task.sleep(for: .milliseconds(2)) }
    }
}

private let away = URL(string: "https://journal.example.com")!
private let home = URL(string: "http://journal.local:8097")!

struct EndpointSelectorTests {
    private func make(home: URL? = home, answer: Bool = true) -> (EndpointSelector, FakeProbe, TestClock) {
        let probe = FakeProbe(answer: answer)
        let clock = TestClock()
        let selector = EndpointSelector(
            away: away, home: home, probe: { await probe.probe($0) }, now: { clock.now })
        return (selector, probe, clock)
    }

    @Test func noHomeUsesAway() async {
        let (selector, probe, _) = make(home: nil)
        #expect(await selector.current() == away)
        #expect(await selector.current() == away)
        #expect(await probe.calls.isEmpty)
        #expect(await selector.lastChoice == away)
    }

    @Test func reachableHomeWins() async {
        let (selector, probe, _) = make()
        #expect(await selector.lastChoice == nil)
        #expect(await selector.current() == home)
        #expect(await probe.calls == [home])
        #expect(await selector.lastChoice == home)
    }

    @Test func unreachableHomeFallsBackToAway() async {
        let (selector, probe, _) = make(answer: false)
        #expect(await selector.current() == away)
        #expect(await probe.calls == [home])
        #expect(await selector.lastChoice == away)
    }

    @Test func choiceIsKeptForFiveMinutes() async {
        let (selector, probe, clock) = make()
        #expect(await selector.current() == home)
        await probe.setAnswer(false)
        clock.advance(.seconds(299))
        #expect(await selector.current() == home)
        #expect(await probe.calls.count == 1)
        clock.advance(.seconds(1))
        #expect(await selector.current() == away)
        #expect(await probe.calls.count == 2)
        // An away choice is kept the same way, then home is tried again.
        await probe.setAnswer(true)
        clock.advance(.seconds(200))
        #expect(await selector.current() == away)
        clock.advance(.seconds(100))
        #expect(await selector.current() == home)
        #expect(await probe.calls.count == 3)
    }

    @Test func invalidateProbesAgain() async {
        let (selector, probe, _) = make()
        #expect(await selector.current() == home)
        await probe.setAnswer(false)
        await selector.invalidate()
        #expect(await selector.lastChoice == nil)
        #expect(await selector.current() == away)
        #expect(await probe.calls.count == 2)
    }

    @Test func reportedFailureMarksHomeDown() async {
        let (selector, probe, clock) = make()
        #expect(await selector.current() == home)
        await selector.reportFailure(home)
        // Away at once, with no probe, until five minutes pass.
        #expect(await selector.current() == away)
        clock.advance(.seconds(299))
        #expect(await selector.current() == away)
        #expect(await probe.calls.count == 1)
        clock.advance(.seconds(1))
        #expect(await selector.current() == home)
        #expect(await probe.calls.count == 2)
        // Or until the next invalidate.
        await selector.reportFailure(home)
        #expect(await selector.current() == away)
        await selector.invalidate()
        #expect(await selector.current() == home)
        #expect(await probe.calls.count == 3)
    }

    @Test func failureOnAwayChangesNothing() async {
        let (selector, probe, _) = make()
        #expect(await selector.current() == home)
        await selector.reportFailure(away)
        #expect(await selector.current() == home)
        #expect(await probe.calls.count == 1)
    }

    @Test func concurrentPicksShareOneProbe() async throws {
        let (selector, probe, _) = make()
        await probe.hold()
        async let a = selector.current()
        async let b = selector.current()
        async let c = selector.current()
        try await probe.waitForCalls(1)
        for _ in 0..<1000 where await selector.probeWaiters < 3 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await selector.probeWaiters == 3)
        await probe.release()
        #expect(await [a, b, c] == [home, home, home])
        #expect(await probe.calls.count == 1)
    }

    @Test func failureDuringProbeWins() async throws {
        let (selector, probe, _) = make()
        await probe.hold()
        async let pick = selector.current()
        try await probe.waitForCalls(1)
        // A request on home failed while the probe was still out: the late "reachable" answer is not used.
        await selector.reportFailure(home)
        await probe.release()
        #expect(await pick == away)
        #expect(await selector.current() == away)
        #expect(await probe.calls.count == 1)
    }

    @Test func invalidateDuringProbeProbesAgain() async throws {
        let (selector, probe, _) = make()
        await probe.script([true, false])
        await probe.hold()
        async let pick = selector.current()
        try await probe.waitForCalls(1)
        // The network changed while the probe was out: its "reachable" answer belongs to the old network.
        await selector.invalidate()
        await probe.release()
        #expect(await pick == away)
        #expect(await probe.calls.count == 2)
    }

    @Test func changingHomeProbesTheNewAddress() async {
        let (selector, probe, _) = make(home: nil)
        #expect(await selector.current() == away)
        let other = URL(string: "http://192.168.1.20:8097")!
        await selector.setHome(other)
        #expect(await selector.home == other)
        #expect(await selector.current() == other)
        #expect(await probe.calls == [other])
        await selector.setHome(nil)
        #expect(await selector.current() == away)
        #expect(await probe.calls.count == 1)
    }
}
