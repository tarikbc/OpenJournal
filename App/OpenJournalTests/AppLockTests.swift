import Foundation
import LocalAuthentication
import Testing
import OpenJournalCore
@testable import OpenJournal

@MainActor
struct AppLockTests {
    private final class Clock: @unchecked Sendable {
        var date = Date(timeIntervalSince1970: 1_000)
    }

    private func makeLock(_ vault: MemoryVault, clock: Clock = Clock()) -> AppLock {
        AppLock(vault: vault, now: { clock.date })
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
        _ = await lock.unlock()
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
        clock.date = clock.date.addingTimeInterval(59)
        lock.willEnterForeground()
        #expect(lock.state == .unlocked)

        lock.didEnterBackground()
        clock.date = clock.date.addingTimeInterval(60)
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
}
