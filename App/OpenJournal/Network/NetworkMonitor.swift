import Foundation
import Network
import OpenJournalCore

/// Watches the network path (Wi-Fi joined or left, VPN up or down) for the life of the app, through a
/// `NetworkChangeDebouncer`.
@MainActor
final class NetworkMonitor {
    /// How long the path must stay quiet before the app proves the home address again and syncs.
    static let settleDelay: Duration = .seconds(2)

    private let monitor = NWPathMonitor()
    private let debouncer: NetworkChangeDebouncer

    init(generation: NetworkGeneration, onSettled: @escaping @MainActor @Sendable () -> Void) {
        let debouncer = NetworkChangeDebouncer(generation: generation, delay: Self.settleDelay, onSettled: onSettled)
        self.debouncer = debouncer
        monitor.pathUpdateHandler = { _ in
            MainActor.assumeIsolated { debouncer.pathChanged() }
        }
        monitor.start(queue: .main)
    }

    deinit {
        monitor.cancel()
    }
}

/// Every path update advances the network generation at once, so no request uses a home choice from the old network.
/// The follow-up (prove again and sync) runs once the updates stop for `delay`.
@MainActor
final class NetworkChangeDebouncer {
    private let generation: NetworkGeneration
    private let delay: Duration
    private let onSettled: @MainActor @Sendable () -> Void
    private var pending: Task<Void, Never>?

    init(generation: NetworkGeneration, delay: Duration, onSettled: @escaping @MainActor @Sendable () -> Void) {
        self.generation = generation
        self.delay = delay
        self.onSettled = onSettled
    }

    func pathChanged() {
        generation.advance()
        pending?.cancel()
        let delay = delay
        let onSettled = onSettled
        pending = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            onSettled()
        }
    }

    deinit {
        pending?.cancel()
    }
}
