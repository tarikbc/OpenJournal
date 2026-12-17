import Foundation
import SwiftUI
import Testing
import OpenJournalCore
@testable import OpenJournal

@MainActor
struct AppModelTests {
    private final class Clock: @unchecked Sendable {
        var instant = ContinuousClock.now
        func advance(_ seconds: Int) { instant = instant.advanced(by: .seconds(seconds)) }
    }

    private struct Rig {
        let vault = MemoryVault()
        let api = InMemoryJournalAPI()
        let clock = Clock()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppModelTests-\(UUID().uuidString)", isDirectory: true)
        var config: AppConfig

        init(setUp: Bool = true) throws {
            config = AppConfig(defaults: UserDefaults(suiteName: "AppModelTests-\(UUID().uuidString)")!)
            if setUp {
                config.serverURL = URL(string: "https://journal.example.test")
                config.immichURL = URL(string: "https://immich.example.test")
                try vault.storeJournalKey(.generate())
                try vault.store("token", for: .deviceToken)
                try vault.store("immich", for: .immichAPIKey)
            }
        }

        @MainActor func model(directory: URL? = nil) -> AppModel {
            let api = api
            let clock = clock
            return AppModel(
                vault: vault, config: config, storeDirectory: directory ?? self.directory,
                makeAPI: { _, _ in api }, now: { clock.instant })
        }
    }

    private func draft(_ body: String) -> Entry {
        Entry(
            id: UUID(), day: "2026-12-17", timeZone: "Europe/London",
            createdAt: Date(timeIntervalSince1970: 1_797_516_309),
            updatedAt: Date(timeIntervalSince1970: 1_797_516_309), body: body)
    }

    @Test func lockDropsRepository() async throws {
        let rig = try Rig()
        let model = rig.model()
        #expect(model.screen == .locked)
        await model.unlock()
        #expect(model.screen == .journal)
        #expect(model.repository != nil)
        await model.syncTask?.value

        model.scenePhase(.background)
        rig.clock.advance(120)
        model.scenePhase(.active)
        #expect(model.repository == nil)
        #expect(model.screen == .locked)
        #expect(model.lock.state == .locked)
    }

    @Test func shortBackgroundKeepsJournalOpen() async throws {
        let rig = try Rig()
        let model = rig.model()
        await model.unlock()
        model.scenePhase(.background)
        rig.clock.advance(5)
        model.scenePhase(.active)
        #expect(model.repository != nil)
        #expect(model.screen == .journal)
    }

    @Test func unlockLoadsAndSyncs() async throws {
        let rig = try Rig()
        // A first run writes an entry and pushes it to the shared in-memory server.
        let first = rig.model()
        await first.unlock()
        let repository = try #require(first.repository)
        _ = try await repository.save(draft("hello"), original: nil)
        #expect(repository.unsyncedIDs.count == 1)
        first.startSync()
        await first.syncTask?.value
        #expect(repository.unsyncedIDs.isEmpty)
        #expect(first.lastSyncError == nil)

        // A second run with a fresh store pulls it in the background after unlock.
        let second = rig.model(directory: rig.directory.appendingPathComponent("second"))
        await second.unlock()
        await second.syncTask?.value
        let pulled = try #require(second.repository)
        #expect(pulled.entries.map(\.body) == ["hello"])
        #expect(pulled.lastSync?.pulled == 1)
    }

    @Test func failedSyncSetsOfflineNote() async throws {
        let rig = try Rig()
        let model = AppModel(
            vault: rig.vault, config: rig.config, storeDirectory: rig.directory,
            makeAPI: { _, _ in OfflineAPI() })
        await model.unlock()
        await model.syncTask?.value
        #expect(model.lastSyncError != nil)
        #expect(model.repository != nil)
    }

    @Test func routesByStoredState() throws {
        // Nothing stored: the server step.
        var rig = try Rig(setUp: false)
        #expect(rig.model().screen == .setup)
        #expect(rig.model().setupFlow?.step == .server)

        // Server and token but no Immich settings: the Immich step.
        rig.config.serverURL = URL(string: "https://journal.example.test")
        try rig.vault.store("token", for: .deviceToken)
        #expect(rig.model().setupFlow?.step == .immich)

        // An empty token counts as missing.
        try rig.vault.store("", for: .deviceToken)
        #expect(rig.model().setupFlow?.step == .server)
        try rig.vault.store("token", for: .deviceToken)

        // Immich set but no journal key: the restore step.
        rig.config.immichURL = URL(string: "https://immich.example.test")
        try rig.vault.store("immich", for: .immichAPIKey)
        #expect(rig.model().setupFlow?.step == .restore)

        // Everything stored: locked.
        try rig.vault.storeJournalKey(.generate())
        let model = rig.model()
        #expect(model.screen == .locked)
        #expect(model.setupFlow == nil)
    }

    @Test func privacyCoverWhenInactive() throws {
        let model = try Rig().model()
        model.scenePhase(.active)
        #expect(!model.isCovered)
        model.scenePhase(.inactive)
        #expect(model.isCovered)
        model.scenePhase(.background)
        #expect(model.isCovered)
        model.scenePhase(.active)
        #expect(!model.isCovered)
    }

    @Test func lockAfterIsClamped() {
        #expect(AppModel.clampedLockAfter(.nan) == 60)
        #expect(AppModel.clampedLockAfter(.infinity) == 60)
        #expect(AppModel.clampedLockAfter(-1) == 60)
        #expect(AppModel.clampedLockAfter(0) == 0)
        #expect(AppModel.clampedLockAfter(120) == 120)
        #expect(AppModel.clampedLockAfter(99_999) == 3600)
    }
}

private struct OfflineAPI: JournalAPI {
    func allChanges(since: Int64) async throws -> (changes: [Change], cursor: Int64, feedId: String) {
        throw URLError(.notConnectedToInternet)
    }
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        throw URLError(.notConnectedToInternet)
    }
}
