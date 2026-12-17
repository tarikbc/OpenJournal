import Foundation
import Observation
import OpenJournalCore

@MainActor @Observable
final class AppLock {
    enum State: Equatable { case locked, unlocked }

    private(set) var state: State = .locked
    private(set) var key: JournalKey?
    var lockAfter: TimeInterval = 60

    @ObservationIgnored private let vault: KeyVault
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var backgroundedAt: Date?

    init(vault: KeyVault, now: @escaping () -> Date = Date.init) {
        self.vault = vault
        self.now = now
    }

    /// Reads the journal key with Face ID. Any error leaves the app locked.
    func unlock() async -> Bool {
        do {
            let key = try await vault.journalKey(reason: "Unlock your journal")
            self.key = key
            state = .unlocked
            return true
        } catch {
            key = nil
            state = .locked
            return false
        }
    }

    func lock() {
        key = nil
        state = .locked
    }

    func didEnterBackground() {
        backgroundedAt = now()
    }

    func willEnterForeground() {
        defer { backgroundedAt = nil }
        guard let backgroundedAt else { return }
        if now().timeIntervalSince(backgroundedAt) >= lockAfter { lock() }
    }
}
