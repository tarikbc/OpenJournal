import Foundation
import Network

/// Calls `onChange` on the main actor when the network path changes (Wi-Fi joined or left, VPN up or down). The first
/// path the monitor reports is the current one, not a change, so it is skipped.
@MainActor
final class NetworkMonitor {
    private let monitor = NWPathMonitor()
    private var last: NWPath?

    init(onChange: @escaping @MainActor @Sendable () -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated {
                guard let self else { return }
                defer { self.last = path }
                guard let last = self.last, last != path else { return }
                onChange()
            }
        }
        monitor.start(queue: .main)
    }

    deinit {
        monitor.cancel()
    }
}
