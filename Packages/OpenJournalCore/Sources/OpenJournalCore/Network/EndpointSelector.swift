import Foundation

/// Picks the address to use for one service (the OpenJournal server or Immich): the home address when it answers,
/// else the away address.
///
/// With no home address it always gives the away address. Otherwise it probes the home address and keeps the
/// choice for `cacheLifetime`. `invalidate()` (the network changed) drops the choice. `reportFailure(_:)` (a request
/// on the home address failed in transport) uses the away address until the next `invalidate()` or for
/// `cacheLifetime`. Callers that pick at the same moment share one probe. The probe brings its own timeout.
public actor EndpointSelector {
    public static let cacheLifetime: Duration = .seconds(300)

    /// The address that works from anywhere.
    public nonisolated let away: URL
    /// The address for the home network, or nil.
    public private(set) var home: URL?

    private let probe: @Sendable (URL) async -> Bool
    private let now: @Sendable () -> ContinuousClock.Instant
    private var choice: (url: URL, at: ContinuousClock.Instant)?
    /// Bumped by `invalidate()`, `reportFailure(_:)` and `setHome(_:)`. A probe answer from an older generation is
    /// dropped.
    private var generation = 0
    private var probing: (task: Task<Bool, Never>, generation: Int)?
    /// Callers waiting for a probe answer (for tests).
    private(set) var probeWaiters = 0

    /// `probe` answers whether the home address is reachable now. It must give up on its own after a short time.
    public init(
        away: URL, home: URL?, probe: @escaping @Sendable (URL) async -> Bool,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.away = away
        self.home = home
        self.probe = probe
        self.now = now
    }

    /// The address of the last pick that still holds, or nil when the next `current()` probes first.
    public var lastChoice: URL? {
        guard home != nil else { return away }
        guard let choice, isFresh(choice.at) else { return nil }
        return choice.url
    }

    /// The address to use now.
    public func current() async -> URL {
        while true {
            guard let home else { return away }
            if let choice, isFresh(choice.at) { return choice.url }
            let task: Task<Bool, Never>
            let started: Int
            if let probing, probing.generation == generation {
                task = probing.task
                started = probing.generation
            } else {
                let probe = self.probe
                task = Task { await probe(home) }
                started = generation
                probing = (task, started)
            }
            probeWaiters += 1
            let reachable = await task.value
            probeWaiters -= 1
            // The network changed, a request failed, or the home address changed while the probe was out.
            guard started == generation else { continue }
            if probing?.task == task { probing = nil }
            let url = reachable ? home : away
            choice = (url, now())
            return url
        }
    }

    /// A request on `url` failed in transport. A failure on the home address sends callers to the away address.
    public func reportFailure(_ url: URL) {
        guard let home, url == home else { return }
        restart()
        choice = (away, now())
    }

    /// The network changed: the next `current()` probes again.
    public func invalidate() {
        restart()
        choice = nil
    }

    /// Uses a new home address (nil for none). The next `current()` probes it.
    public func setHome(_ url: URL?) {
        home = url
        invalidate()
    }

    private func restart() {
        generation += 1
        probing?.task.cancel()
        probing = nil
    }

    private func isFresh(_ at: ContinuousClock.Instant) -> Bool {
        now() - at < Self.cacheLifetime
    }
}
