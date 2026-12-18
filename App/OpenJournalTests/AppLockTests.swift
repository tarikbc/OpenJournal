import Foundation
import LocalAuthentication
import Security
import Testing
import OpenJournalCore
@testable import OpenJournal

@MainActor
struct AppLockTests {
    private final class Clock: @unchecked Sendable {
        var instant = ContinuousClock.now
        func advance(_ seconds: Int) { instant = instant.advanced(by: .seconds(seconds)) }
    }

    private func makeLock(_ vault: MemoryVault, clock: Clock = Clock()) -> AppLock {
        AppLock(vault: vault, now: { clock.instant }, biometryLockedOut: { false })
    }

    /// Whether Face ID is locked out now, as the test sets it.
    private final class Biometry: @unchecked Sendable {
        private let lock = NSLock()
        private var _lockedOut = false
        var lockedOut: Bool {
            get { lock.withLock { _lockedOut } }
            set { lock.withLock { _lockedOut = newValue } }
        }
    }

    @Test func unlockReadsKey() async throws {
        let vault = MemoryVault()
        let key = JournalKey.generate(keyVersion: 3)
        try vault.storeJournalKey(key)
        let lock = makeLock(vault)
        #expect(lock.state == .locked)
        let ok = await lock.unlock()
        #expect(ok)
        #expect(lock.state == .unlocked)
        #expect(lock.key?.rawRepresentation == key.rawRepresentation)
        #expect(lock.key?.keyVersion == 3)
        #expect(vault.lastReason == "Unlock your journal")
    }

    @Test func cancelKeepsLocked() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        vault.failure = LAError(.userCancel)
        let lock = makeLock(vault)
        let ok = await lock.unlock()
        #expect(!ok)
        #expect(lock.state == .locked)
        #expect(lock.key == nil)
    }

    @Test func failedAuthenticationKeepsLocked() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        vault.failure = LAError(.authenticationFailed)
        let lock = makeLock(vault)
        #expect(await lock.unlock() == false)
        #expect(lock.state == .locked)
        #expect(lock.key == nil)
    }

    @Test func lockDropsKey() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        let lock = makeLock(vault)
        #expect(await lock.unlock())
        #expect(lock.key != nil)
        lock.lock()
        #expect(lock.state == .locked)
        #expect(lock.key == nil)
    }

    @Test func locksAfterBackgroundTime() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        let clock = Clock()
        let lock = makeLock(vault, clock: clock)
        #expect(lock.lockAfter == 60)

        _ = await lock.unlock()
        lock.didEnterBackground()
        clock.advance(59)
        lock.willEnterForeground()
        #expect(lock.state == .unlocked)

        lock.didEnterBackground()
        clock.advance(60)
        lock.willEnterForeground()
        #expect(lock.state == .locked)
        #expect(lock.key == nil)
    }

    @Test func foregroundWithoutBackgroundDoesNothing() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        let lock = makeLock(vault)
        _ = await lock.unlock()
        lock.willEnterForeground()
        #expect(lock.state == .unlocked)
    }

    @Test func repeatedBackgroundKeepsFirstTime() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        let clock = Clock()
        let lock = makeLock(vault, clock: clock)
        _ = await lock.unlock()
        lock.didEnterBackground()
        clock.advance(40)
        lock.didEnterBackground()
        clock.advance(20)
        lock.willEnterForeground()
        #expect(lock.state == .locked)
    }

    @Test func negativeElapsedLocks() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        let clock = Clock()
        let lock = makeLock(vault, clock: clock)
        _ = await lock.unlock()
        clock.advance(100)
        lock.didEnterBackground()
        clock.advance(-50)
        lock.willEnterForeground()
        #expect(lock.state == .locked)
        #expect(lock.key == nil)
    }

    @Test func lockDuringUnlockWins() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        vault.holdReads()
        let lock = makeLock(vault)
        let pending = Task { await lock.unlock() }
        while vault.readsStarted == 0 { await Task.yield() }
        lock.lock()
        vault.releaseReads()
        #expect(await pending.value == false)
        #expect(lock.state == .locked)
        #expect(lock.key == nil)
    }

    @Test func concurrentUnlocksShareOneRead() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        vault.holdReads()
        let lock = makeLock(vault)
        let first = Task { await lock.unlock() }
        while vault.readsStarted == 0 { await Task.yield() }
        let second = Task { await lock.unlock() }
        await Task.yield()
        vault.releaseReads()
        #expect(await first.value)
        #expect(await second.value)
        #expect(vault.readsStarted == 1)
        #expect(lock.state == .unlocked)
    }

    @Test func lockoutShowsMessage() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        let biometry = Biometry()
        let lock = AppLock(vault: vault, biometryLockedOut: { biometry.lockedOut })
        #expect(lock.lockoutMessage == nil)

        // Too many failed Face ID tries: the Keychain read fails, and Face ID is locked until the passcode is used.
        vault.failure = KeyVaultError.accessControlFailed(domain: "com.apple.LocalAuthentication", code: -8)
        biometry.lockedOut = true
        #expect(await lock.unlock() == false)
        #expect(lock.state == .locked)
        #expect(lock.lockoutMessage == "Face ID is locked. Unlock your iPhone with its passcode, then try again.")

        // The passcode unlocked Face ID again: the next good unlock clears the message.
        vault.failure = nil
        biometry.lockedOut = false
        #expect(await lock.unlock())
        #expect(lock.lockoutMessage == nil)
    }

    /// A Keychain read that fails (not a cancel, not a failed Face ID, not the lockout) keeps the app locked and says
    /// so under the unlock button.
    @Test func keychainFailureShowsMessage() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        let lock = makeLock(vault)

        vault.failure = KeyVaultError.keychain(errSecInteractionNotAllowed)
        #expect(await lock.unlock() == false)
        #expect(lock.state == .locked)
        #expect(lock.lockoutMessage == "Could not read this iPhone's Keychain.")
        #expect(!lock.needsRecoveryKey)

        // A cancelled or failed Face ID is no Keychain failure: no message.
        for failure: Error in [
            LAError(.userCancel), LAError(.authenticationFailed), KeyVaultError.keychain(errSecUserCanceled),
            KeyVaultError.keychain(errSecAuthFailed),
        ] {
            vault.failure = KeyVaultError.malformedValue
            #expect(await lock.unlock() == false)
            #expect(lock.lockoutMessage == "Could not read this iPhone's Keychain.")
            vault.failure = failure
            #expect(await lock.unlock() == false)
            #expect(lock.lockoutMessage == nil, "\(failure)")
        }

        // A good unlock clears it.
        vault.failure = KeyVaultError.keychain(errSecNotAvailable)
        #expect(await lock.unlock() == false)
        #expect(lock.lockoutMessage == "Could not read this iPhone's Keychain.")
        vault.failure = nil
        #expect(await lock.unlock())
        #expect(lock.lockoutMessage == nil)

        // The app could not read its secrets to pick a screen: the same message.
        lock.lock()
        lock.keychainUnreadable()
        #expect(lock.lockoutMessage == "Could not read this iPhone's Keychain.")
    }

    @Test func missingKeyNeedsRecovery() async throws {
        let vault = MemoryVault()
        let lock = makeLock(vault)
        #expect(await lock.unlock() == false)
        #expect(lock.state == .locked)
        #expect(lock.needsRecoveryKey)

        try vault.storeJournalKey(.generate())
        #expect(await lock.unlock())
        #expect(lock.needsRecoveryKey == false)
    }
}
