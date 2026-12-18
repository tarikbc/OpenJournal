import Foundation
import LocalAuthentication
import Observation
import OpenJournalCore
import Security

@MainActor @Observable
final class AppLock {
    enum State: Equatable { case locked, unlocked }

    private(set) var state: State = .locked
    private(set) var key: JournalKey?
    private(set) var needsRecoveryKey = false
    var lockAfter: TimeInterval = 60
    /// Shown under the unlock button after a failed unlock: Face ID is locked out, or the Keychain could not be read.
    /// Nil after a good unlock, and after a cancelled or failed Face ID.
    private(set) var lockoutMessage: String?

    @ObservationIgnored private let vault: KeyVault
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private let biometryLockedOut: @Sendable () -> Bool
    @ObservationIgnored private var backgroundedAt: ContinuousClock.Instant?
    /// Bumped by `lock()`. A read that started before the bump must not unlock.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var inFlight: Task<Bool, Never>?

    init(
        vault: KeyVault, now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        biometryLockedOut: @escaping @Sendable () -> Bool = AppLock.isBiometryLockedOut
    ) {
        self.vault = vault
        self.now = now
        self.biometryLockedOut = biometryLockedOut
    }

    static let biometryLockoutMessage = "Face ID is locked. Unlock your iPhone with its passcode, then try again."
    static let keychainMessage = "Could not read this iPhone's Keychain."

    /// Face ID refuses to run after too many failed tries, until the iPhone is unlocked with its passcode (2a M14).
    nonisolated static func isBiometryLockedOut() -> Bool {
        var error: NSError?
        guard !LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            return false
        }
        return error?.domain == LAErrorDomain && error?.code == LAError.Code.biometryLockout.rawValue
    }

    /// The app could not read its secrets from the Keychain to pick its screen: the lock screen says so.
    func keychainUnreadable() {
        lockoutMessage = Self.keychainMessage
    }

    /// The message after an unlock that failed with `error`. A missing key has its own text on the lock screen (the
    /// recovery key); a cancelled or failed Face ID needs none.
    private func message(for error: Error) -> String? {
        if (error as? KeyVaultError) == .notFound { return nil }
        if biometryLockedOut() { return Self.biometryLockoutMessage }
        return Self.isKeychainFailure(error) ? Self.keychainMessage : nil
    }

    /// A Keychain read that failed for another reason than the user: not a cancelled or failed Face ID.
    private static func isKeychainFailure(_ error: Error) -> Bool {
        switch error as? KeyVaultError {
        case .keychain(let status): status != errSecUserCanceled && status != errSecAuthFailed
        case .malformedValue, .accessControlFailed: true
        case .notFound, nil: false
        }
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
                self.lockoutMessage = nil
                self.state = .unlocked
                return true
            case .failure(let error):
                self.key = nil
                self.state = .locked
                self.needsRecoveryKey = (error as? KeyVaultError) == .notFound
                self.lockoutMessage = self.message(for: error)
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
