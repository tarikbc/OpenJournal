import Foundation

/// Picks the address to use for one service (the OpenJournal server or Immich): the home address when it answers,
/// else the away address.
///
/// With no home address it always gives the away address. Otherwise it probes the home address and keeps the
/// choice for `cacheLifetime`, and only while `network` stays the same. `invalidate()` drops the choice.
/// `reportFailure(_:)` (a request on the home address failed in transport) uses the away address until the next
/// `invalidate()`, network change, or `cacheLifetime`. A cached home choice is also dropped when `homeIsValid` says
/// no. Callers that pick at the same moment share one probe. The probe brings its own timeout.
public actor EndpointSelector {
    public static let cacheLifetime: Duration = .seconds(300)

    /// The address that works from anywhere.
    public nonisolated let away: URL
    /// The network changes this selector follows, if any.
    public nonisolated let network: NetworkGeneration?
    /// The address for the home network, or nil.
    public private(set) var home: URL?

    private let probe: @Sendable (URL) async -> Bool
    private let homeIsValid: (@Sendable () async -> Bool)?
    private let now: @Sendable () -> ContinuousClock.Instant
    private var choice: (url: URL, at: ContinuousClock.Instant, network: Int)?
    /// Bumped by `invalidate()`, `reportFailure(_:)` and `setHome(_:)`. A probe answer from an older generation is
    /// dropped.
    private var generation = 0
    private var probing: (task: Task<Bool, Never>, generation: Int, network: Int)?
    /// Callers waiting for a probe answer (for tests).
    private(set) var probeWaiters = 0

    /// `probe` answers whether the home address is reachable now. It must give up on its own after a short time.
    /// `homeIsValid` is asked again each time a cached home choice would be used.
    public init(
        away: URL, home: URL?, probe: @escaping @Sendable (URL) async -> Bool, network: NetworkGeneration? = nil,
        homeIsValid: (@Sendable () async -> Bool)? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.away = away
        self.home = home
        self.probe = probe
        self.network = network
        self.homeIsValid = homeIsValid
        self.now = now
    }

    /// The address of the last pick that still holds, or nil when the next `current()` probes first.
    public var lastChoice: URL? {
        guard home != nil else { return away }
        guard let choice, isFresh(choice) else { return nil }
        return choice.url
    }

    /// The home address is the pick that holds now (for the server: it proved itself on this network).
    public var isUsingHome: Bool {
        guard let home else { return false }
        return lastChoice == home
    }

    /// The address to use now.
    public func current() async -> URL {
        while true {
            guard let home else { return away }
            if let choice, isFresh(choice) {
                guard choice.url == home, let homeIsValid else { return choice.url }
                let asked = generation
                let valid = await homeIsValid()
                // While the check ran, an invalidate, a failure or a network change may have made the choice stale.
                guard asked == generation, let still = self.choice, still.url == home, isFresh(still) else { continue }
                if valid { return home }
                self.choice = nil
                continue
            }
            let task: Task<Bool, Never>
            let started: Int
            let startedNetwork: Int
            if let probing, probing.generation == generation, probing.network == networkValue {
                task = probing.task
                started = probing.generation
                startedNetwork = probing.network
            } else {
                probing?.task.cancel()
                let probe = self.probe
                task = Task { await probe(home) }
                started = generation
                startedNetwork = networkValue
                probing = (task, started, startedNetwork)
            }
            probeWaiters += 1
            let reachable = await task.value
            probeWaiters -= 1
            // The network changed, a request failed, or the home address changed while the probe was out.
            guard started == generation, startedNetwork == networkValue else { continue }
            if probing?.task == task { probing = nil }
            let url = reachable ? home : away
            choice = (url, now(), startedNetwork)
            return url
        }
    }

    /// A request on `url` failed in transport. A failure on the home address sends callers to the away address.
    public func reportFailure(_ url: URL) {
        guard let home, url == home else { return }
        restart()
        choice = (away, now(), networkValue)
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

    private var networkValue: Int { network?.value ?? 0 }

    private func isFresh(_ choice: (url: URL, at: ContinuousClock.Instant, network: Int)) -> Bool {
        choice.network == networkValue && now() - choice.at < Self.cacheLifetime
    }
}

extension EndpointSelector {
    /// Immich's selector. Immich cannot prove anything itself, so its home address is used only on the host of the
    /// server's proven home address (`HealthProbe.immichOnProvenServer`), and its home choice never outlives that
    /// proof: it follows the server's network changes, and it is dropped as soon as the server stops using home.
    public static func immich(
        away: URL, home: URL?, server: EndpointSelector, ping: @escaping @Sendable (URL) async -> Bool,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) -> EndpointSelector {
        EndpointSelector(
            away: away, home: home, probe: HealthProbe.immichOnProvenServer(server, ping: ping), network: server.network,
            homeIsValid: { await server.isUsingHome }, now: now)
    }
}
