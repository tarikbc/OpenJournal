import Foundation
import Synchronization

@testable import TimelinePlaces

/// A clock that never waits: `now` is the sum of all sleeps so far.
final class FakeClock: Sendable {
    private let state = Mutex<[Duration]>([])

    /// Every sleep, in order.
    var sleeps: [Duration] { state.withLock { $0 } }

    var now: Duration { state.withLock { $0.reduce(.zero, +) } }

    var clock: NamingClock {
        NamingClock(
            now: { [self] in now },
            sleep: { [self] duration in
                try Task.checkCancellation()
                state.withLock { $0.append(duration) }
            })
    }
}

/// Apple's reverse geocoding in memory. A point within 1 m of a table position gets that name;
/// any other point gets `defaultName` (nil by default). Calls can fail by call number (1-based),
/// for one position (every call within 1 m), or all of them.
actor FakeGeocoder: PlaceGeocoding {
    struct Failure: Error, Equatable {}

    private let table: [(position: GeoPosition, name: PlaceName)]
    private let defaultName: PlaceName?
    private let failingCalls: Set<Int>
    private let failingPosition: GeoPosition?
    private let failsAll: Bool
    private let error: any Error
    private let clock: FakeClock?

    /// The points asked for, in order.
    private(set) var calls: [GeoPosition] = []
    /// The clock's `now` at each call (zero without a clock).
    private(set) var times: [Duration] = []

    init(
        _ table: [(GeoPosition, PlaceName)] = [], defaultName: PlaceName? = nil,
        failingCalls: Set<Int> = [], failingAt failingPosition: GeoPosition? = nil,
        failsAll: Bool = false, error: any Error = Failure(), clock: FakeClock? = nil
    ) {
        self.table = table.map { (position: $0.0, name: $0.1) }
        self.defaultName = defaultName
        self.failingCalls = failingCalls
        self.failingPosition = failingPosition
        self.failsAll = failsAll
        self.error = error
        self.clock = clock
    }

    func name(at position: GeoPosition) async throws -> PlaceName? {
        calls.append(position)
        times.append(clock?.now ?? .zero)
        if failsAll || failingCalls.contains(calls.count)
            || failingPosition.map({ $0.meters(to: position) <= 1 }) == true
        {
            throw error
        }
        return table.first { $0.position.meters(to: position) <= 1 }?.name ?? defaultName
    }
}

/// Lines said by a `progress` closure.
final class Lines: Sendable {
    private let state = Mutex<[String]>([])
    var all: [String] { state.withLock { $0 } }
    func add(_ line: String) { state.withLock { $0.append(line) } }
}
