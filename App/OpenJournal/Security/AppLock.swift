import Foundation
import Observation
import OpenJournalCore

@MainActor @Observable
final class AppLock {
    enum State: Equatable { case locked, unlocked }

    private(set) var state: State = .locked
    private(set) var key: JournalKey?
    private(set) var needsRecoveryKey = false
    var lockAfter: TimeInterval = 60

    @ObservationIgnored private let vault: KeyVault
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private var backgroundedAt: ContinuousClock.Instant?
    /// Bumped by `lock()`. A read that started before the bump must not unlock.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var inFlight: Task<Bool, Never>?

    init(vault: KeyVault, now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.vault = vault
        self.now = now
    }

    /// Reads the journal key with Face ID. Any error leaves the app locked.
    /// Concurrent calls share one read; a `lock()` during the read wins.
    func unlock() async -> Bool {
        if let inFlight { return await inFlight.value }
        let started = generation
        let vault = vault
        let task = Task { @MainActor [weak self] in
            let result: Result<JournalKey, Error>
            do {
                result = .success(try await vault.journalKey(reason: "Unlock your journal"))
            } catch {
                result = .failure(error)
            }
            guard let self, self.generation == started else { return false }
            switch result {
            case .success(let key):
                self.key = key
                self.needsRecoveryKey = false
                self.state = .unlocked
                return true
            case .failure(let error):
                self.key = nil
                self.state = .locked
                self.needsRecoveryKey = (error as? KeyVaultError) == .notFound
                return false
            }
        }
        inFlight = task
        let result = await task.value
        if generation == started { inFlight = nil }
        return result
    }

    func lock() {
        generation += 1
        inFlight = nil
        key = nil
        state = .locked
    }

    func didEnterBackground() {
        if backgroundedAt == nil { backgroundedAt = now() }
    }

    func willEnterForeground() {
        guard let since = backgroundedAt else { return }
        backgroundedAt = nil
        let elapsed = since.duration(to: now())
        if elapsed < .zero || elapsed >= .seconds(lockAfter) { lock() }
    }
}
