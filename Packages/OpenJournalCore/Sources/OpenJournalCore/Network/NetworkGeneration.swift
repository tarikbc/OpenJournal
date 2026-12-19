import Foundation
import Synchronization

/// Counts network changes. A selector made with it drops a choice made on an older network, so a home address proven
/// on one network is never used on the next. `advance()` is synchronous: after it returns, the next pick probes again,
/// whatever runs next.
///
/// Work that holds an address for a long time (a video player streams from one URL) follows `changes()` and picks
/// again after each change.
public final class NetworkGeneration: Sendable {
    private struct State {
        var count = 0
        var watchers: [UUID: AsyncStream<Int>.Continuation] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    public var value: Int { state.withLock { $0.count } }

    public func advance() {
        let (value, watchers) = state.withLock { state in
            state.count += 1
            return (state.count, Array(state.watchers.values))
        }
        for watcher in watchers { watcher.yield(value) }
    }

    /// The new value after each `advance()` from now on. Changes that come faster than the reader collapse into the
    /// newest. The stream ends when its reader stops (for example when its task is cancelled).
    public func changes() -> AsyncStream<Int> {
        let (stream, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        state.withLock { $0.watchers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.watchers.removeValue(forKey: id) }
        }
        return stream
    }

    /// Returns at the first `advance()` after the value `seen` (at once when the value already moved past it), or when
    /// the task is cancelled. Unlike a `changes()` reader that stops early, it leaves no watcher behind.
    public func waitForChange(after seen: Int) async {
        let (stream, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.watchers.removeValue(forKey: id) }
        }
        state.withLock { $0.watchers[id] = continuation }
        defer { continuation.finish() }
        // Checked after the watcher is in: a change between the two is not missed.
        guard value == seen else { return }
        for await _ in stream { return }
    }

    /// Streams that are still read (for tests).
    var watcherCount: Int { state.withLock { $0.watchers.count } }
}
