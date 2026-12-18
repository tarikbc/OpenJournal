import Foundation
import Synchronization

/// Counts network changes. A selector made with it drops a choice made on an older network, so a home address proven
/// on one network is never used on the next. `advance()` is synchronous: after it returns, the next pick probes again,
/// whatever runs next.
public final class NetworkGeneration: Sendable {
    private let count = Mutex(0)

    public init() {}

    public var value: Int { count.withLock { $0 } }

    public func advance() { count.withLock { $0 += 1 } }
}
