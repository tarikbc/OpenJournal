import Foundation
import UIKit

/// A hold on background time from iOS (`beginBackgroundTask`).
struct BackgroundTimeToken: Hashable, Sendable {
    let rawValue: Int
}

/// Asks iOS for time to finish a short job after the app leaves the foreground, so a suspension does not stop it
/// halfway. `SystemBackgroundTime` is the real one; tests use a fake that can end the time early.
@MainActor
protocol BackgroundTime: AnyObject {
    /// Starts a hold. `expired` runs when iOS ends the time before `end(_:)`; the hold ends right after it.
    func begin(_ name: String, expired: @escaping @MainActor () -> Void) -> BackgroundTimeToken
    func end(_ token: BackgroundTimeToken)
}

/// `UIApplication.beginBackgroundTask`.
@MainActor
final class SystemBackgroundTime: BackgroundTime {
    func begin(_ name: String, expired: @escaping @MainActor () -> Void) -> BackgroundTimeToken {
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { expired() }
        return BackgroundTimeToken(rawValue: id.rawValue)
    }

    func end(_ token: BackgroundTimeToken) {
        let id = UIBackgroundTaskIdentifier(rawValue: token.rawValue)
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
    }
}

/// One hold on background time, ended once: by `end()`, or after `expired` when iOS ends the time first.
@MainActor
final class BackgroundHold {
    private let time: any BackgroundTime
    private var token: BackgroundTimeToken?

    init(_ time: any BackgroundTime, name: String, expired: @escaping @MainActor () -> Void) {
        self.time = time
        // The handler keeps the hold until the time ends, so an expiry always ends the hold (iOS stops an app that
        // does not end it). Ending the hold releases the handler.
        token = time.begin(name) { [self] in
            expired()
            end()
        }
    }

    var isHeld: Bool { token != nil }

    func end() {
        guard let token else { return }
        self.token = nil
        time.end(token)
    }
}
