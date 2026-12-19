import Foundation
import OpenJournalCore
import Security
import SwiftUI
import Testing
@testable import OpenJournal

/// Settings (screen 8): the server and Immich statuses, the Immich key, Lock after, Appearance and the habit start.
@MainActor
struct SettingsTests {
    /// Immich for the status check and the key check. The test changes its answers; it records the keys it got.
    private final class FakeImmich: ImmichProbe, @unchecked Sendable {
        private let lock = NSLock()
        private var _version = "3.0.1"
        private var _accessError: Error?
        private var _keys: [String] = []

        var version: String {
            get { lock.withLock { _version } }
            set { lock.withLock { _version = newValue } }
        }
        var accessError: Error? {
            get { lock.withLock { _accessError } }
            set { lock.withLock { _accessError = newValue } }
        }
        /// The key of each client the app made.
        var keys: [String] { lock.withLock { _keys } }

        func client(key: String) -> any ImmichProbe {
            lock.withLock { _keys.append(key) }
            return self
        }

        func serverVersion() async throws -> String { version }
        func checkAccess() async throws { if let accessError { throw accessError } }
    }

    /// A vault whose `store` fails, as the Keychain does without a passcode.
    private final class RefusingVault: KeyVault, @unchecked Sendable {
        let inner = MemoryVault()
        func storeJournalKey(_ key: JournalKey) throws { try inner.storeJournalKey(key) }
        func journalKey(reason: String) async throws -> JournalKey { try await inner.journalKey(reason: reason) }
        func hasJournalKey() -> Bool { inner.hasJournalKey() }
        func store(_ secret: String, for name: SecretName) throws { throw KeyVaultError.keychain(errSecNotAvailable) }
        func secret(_ name: SecretName) throws -> String? { try inner.secret(name) }
        func removeAll() throws { try inner.removeAll() }
    }

    /// Counts the calls of an `onSaved`.
    @MainActor private final class Counter {
        var count = 0
    }

    /// A set-up app on fakes: an in-memory server, Immich through `immich`, fake notifications and day marker.
    private struct Rig {
        let vault = MemoryVault()
        let immich = FakeImmich()
        let api = InMemoryJournalAPI()
        let suite = "SettingsTests-\(UUID().uuidString)"
        let defaults: UserDefaults
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SettingsTests-\(UUID().uuidString)", isDirectory: true)

        init() throws {
            guard let defaults = UserDefaults(suiteName: suite) else { preconditionFailure("no defaults") }
            self.defaults = defaults
            var config = AppConfig(defaults: defaults)
            config.serverURL = URL(string: "https://journal.example.test")
            config.immichURL = URL(string: "https://immich.example.test")
            try vault.storeJournalKey(.generate())
            try vault.store("token", for: .deviceToken)
            try vault.store("old-key", for: .immichAPIKey)
        }

        /// The settings as a new launch reads them.
        var stored: AppConfig { AppConfig(defaults: defaults) }

        @MainActor func model(
            directory: URL? = nil, endpoints: EndpointFactory = EndpointFactory(),
            currentDate: @escaping () -> Date = Date.init
        ) -> AppModel {
            let api = api
            let immich = immich
            return AppModel(
                vault: vault, config: stored, storeDirectory: directory ?? self.directory, makeAPI: { _, _ in api },
                makeKeyringServer: { _, _ in api }, immichProbe: { _, key in immich.client(key: key) },
                endpoints: endpoints,
                biometryLockedOut: { false }, currentDate: currentDate, notificationCenter: NotificationCenter(),
                notifications: FakeNotifications(), marker: .temporary(), moodInferrer: nil)
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private let english = Locale(identifier: "en_GB")

    private func entry(_ day: String) -> Entry {
        let written = RemindersTests.at("\(day) 21:00")
        return Entry(
            id: UUID(), day: day, timeZone: TimeZone.current.identifier, createdAt: written, updatedAt: written,
            title: "An entry", body: "Text.")
    }

    // MARK: Sync status

    @Test func serverStatusText() {
        let now = RemindersTests.at("2026-12-18 21:00")
        let twoMinutesAgo = now.addingTimeInterval(-120)
        let home = SyncStatusModel.text(.synced(twoMinutesAgo, home: true), now: now, locale: english)
        #expect(home.hasPrefix("Synced ") && home.hasSuffix(" · Home"))
        #expect(home == "Synced 2 min ago · Home")
        let away = SyncStatusModel.text(.synced(twoMinutesAgo, home: false), now: now, locale: english)
        #expect(away == "Synced 2 min ago · Away")
        // A sync this second, and a clock that went back, both read "now".
        #expect(SyncStatusModel.text(.synced(now, home: false), now: now, locale: english) == "Synced now · Away")
        #expect(
            SyncStatusModel.text(.synced(now.addingTimeInterval(30), home: false), now: now, locale: english)
                == "Synced now · Away")
        // The iPhone's language: the same words in another one.
        let portuguese = SyncStatusModel.text(
            .synced(twoMinutesAgo, home: true), now: now, locale: Locale(identifier: "pt_BR"))
        #expect(portuguese.hasPrefix("Synced ") && portuguese.hasSuffix(" · Home") && portuguese != home)
        #expect(SyncStatusModel.text(.synced(nil, home: false), now: now) == "Not synced yet")
        #expect(SyncStatusModel.text(.synced(nil, home: true), now: now) == "Not synced yet")
        #expect(SyncStatusModel.text(.offline, now: now) == "Offline")
        #expect(SyncStatusModel.text(.unpaired, now: now) == "Not paired")
    }

    @Test func serverStatusFollowsTheSync() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let wall = RemindersTests.at("2026-12-18 21:00")
        let model = rig.model(currentDate: { wall })
        let status = SyncStatusModel(model: model)
        #expect(status.server == .synced(nil, home: false))
        await model.unlock()
        await model.syncTask?.value
        #expect(status.server == .synced(wall, home: false))
        #expect(SyncStatusModel.text(status.server, now: wall, locale: english) == "Synced now · Away")
    }

    @Test func immichStatus() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        await model.unlock()
        let status = SyncStatusModel(model: model)
        #expect(status.immich == .checking)
        #expect(SyncStatusModel.text(.checking) == "Checking…")

        // Immich answers and takes the stored key; no home address, so it is away.
        await status.refresh()
        #expect(status.immich == .connected(home: false))
        #expect(SyncStatusModel.text(status.immich) == "Connected · Away")
        #expect(SyncStatusModel.text(.connected(home: true)) == "Connected · Home")
        #expect(rig.immich.keys.allSatisfy { $0 == "old-key" } && !rig.immich.keys.isEmpty)

        rig.immich.accessError = ImmichError.unauthorized
        await status.refresh()
        #expect(status.immich == .keyRefused)
        #expect(SyncStatusModel.text(status.immich) == "Key refused")
        rig.immich.accessError = ImmichError.forbidden
        await status.refresh()
        #expect(status.immich == .keyRefused)

        rig.immich.accessError = URLError(.notConnectedToInternet)
        await status.refresh()
        #expect(status.immich == .offline)
        #expect(SyncStatusModel.text(status.immich) == "Offline")

        // No key stored: not set up.
        try rig.vault.store("", for: .immichAPIKey)
        await status.refresh()
        #expect(status.immich == .notSetUp)
        #expect(SyncStatusModel.text(status.immich) == "Not set up")
    }

    @Test func statusShowsTheHomeAddresses() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        var config = rig.stored
        config.serverHomeURL = URL(string: "http://journal.local:8097")
        config.immichHomeURL = URL(string: "http://journal.local:2283")
        config.deviceId = "0123456789abcdef0123456789abcdef"
        // The server's home address proves itself, and Immich answers on the same host.
        let endpoints = EndpointFactory(makeServerProof: { _, _ in { _ in true } }, immichPing: { _ in true })
        let model = rig.model(endpoints: endpoints)
        await model.unlock()
        await model.syncTask?.value
        let status = SyncStatusModel(model: model)
        await status.refresh()
        #expect(status.immich == .connected(home: true))
        guard case .synced(let date, home: true) = status.server else {
            Issue.record("expected a sync on the home address, got \(status.server)")
            return
        }
        #expect(date != nil)
    }

    // MARK: Immich key

    @Test func immichKeyChecksVersionAndAccess() async throws {
        let vault = MemoryVault()
        try vault.store("old-key", for: .immichAPIKey)
        let immich = FakeImmich()
        immich.version = "2.9.0"
        let saved = Counter()
        let model = ImmichKeyModel(
            immichURL: try #require(URL(string: "https://immich.example.test")), selector: nil, vault: vault,
            makeImmich: { _, key in immich.client(key: key) }, onSaved: { saved.count += 1 })

        #expect(await model.save(apiKey: "new-key") == false)
        #expect(model.errorMessage == "This Immich version is not supported. OpenJournal needs Immich 3 or 4.")
        #expect(immich.keys == ["new-key"])
        immich.version = "5.0.0"
        #expect(await model.save(apiKey: "new-key") == false)
        #expect(model.errorMessage == "This Immich version is not supported. OpenJournal needs Immich 3 or 4.")

        immich.version = "3.1.0"
        immich.accessError = ImmichError.forbidden
        #expect(await model.save(apiKey: "new-key") == false)
        #expect(model.errorMessage == "Immich refused the key. Check that it has asset.read and asset.view.")
        immich.accessError = ImmichError.unauthorized
        #expect(await model.save(apiKey: "new-key") == false)
        #expect(model.errorMessage == "Immich refused the key. Check that it has asset.read and asset.view.")

        immich.accessError = URLError(.cannotConnectToHost)
        #expect(await model.save(apiKey: "new-key") == false)
        #expect(model.errorMessage == "Could not reach Immich.")

        // Nothing was stored, and nothing else was told.
        #expect(try vault.secret(.immichAPIKey) == "old-key")
        #expect(saved.count == 0)
        #expect(!model.isWorking)

        // A key that works but cannot be stored on this iPhone.
        let refusing = RefusingVault()
        try refusing.inner.store("old-key", for: .immichAPIKey)
        immich.accessError = nil
        let stuck = ImmichKeyModel(
            immichURL: try #require(URL(string: "https://immich.example.test")), selector: nil, vault: refusing,
            makeImmich: { _, key in immich.client(key: key) }, onSaved: { saved.count += 1 })
        #expect(await stuck.save(apiKey: "new-key") == false)
        #expect(stuck.errorMessage == SetupFlow.vaultMessage)
        #expect(try refusing.secret(.immichAPIKey) == "old-key")
        #expect(saved.count == 0)

        // An empty key is never sent.
        let count = immich.keys.count
        #expect(await model.save(apiKey: "  \n") == false)
        #expect(immich.keys.count == count)

        // Immich 4 keeps the API OpenJournal uses: its key is checked and stored.
        immich.version = "4.0.0"
        #expect(await model.save(apiKey: "new-key"))
        #expect(model.errorMessage == nil)
        #expect(try vault.secret(.immichAPIKey) == "new-key")
        #expect(saved.count == 1)
    }

    @Test func immichKeyChangeRebuildsMedia() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        await model.unlock()
        let old = try #require(model.media)
        // A video plays with the old key.
        let video = VideoModel(
            assetId: UUID().uuidString,
            media: FakeMedia(
                picture: .failure(URLError(.notConnectedToInternet)), video: URL(string: "https://example.test/v")!),
            statuses: VideoModel.steady)
        model.videoPlayback.add(video)
        await video.load()
        guard case .ready(let player) = video.state else {
            Issue.record("expected a player, got \(video.state)")
            return
        }

        let saved = Counter()
        let made = model.makeImmichKeyModel(onSaved: { saved.count += 1 })
        let keyModel = try #require(made)
        #expect(await keyModel.save(apiKey: " new-key\n"))
        #expect(keyModel.errorMessage == nil)
        #expect(try rig.vault.secret(.immichAPIKey) == "new-key")
        #expect(saved.count == 1)
        #expect(rig.immich.keys.last == "new-key")

        // The media layer is made again on the new key, and the player with the old key stopped.
        let media = try #require(model.media)
        #expect(media !== old)
        let request = await media.endpoint.client().playbackRequest(id: UUID().uuidString)
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "new-key")
        #expect(player.currentItem == nil)
        #expect(video.state == .loading)
    }

    // MARK: Security and journal

    @Test func lockAfterChoiceApplies() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        #expect(model.lock.lockAfter == 60)
        #expect(AppModel.lockAfterChoices == [0, 60, 300, 900, 3600])
        #expect(
            AppModel.lockAfterChoices.map { SettingsCopy.lockAfter($0) }
                == ["Immediately", "1 minute", "5 minutes", "15 minutes", "1 hour"])

        model.setLockAfter(300)
        #expect(rig.stored.lockAfter == 300 && model.lock.lockAfter == 300)
        // The next launch reads it.
        #expect(rig.model().lock.lockAfter == 300)
        model.setLockAfter(0)
        #expect(rig.stored.lockAfter == 0 && model.lock.lockAfter == 0)
        // Never more than an hour.
        model.setLockAfter(99_999)
        #expect(rig.stored.lockAfter == 3600 && model.lock.lockAfter == 3600)
    }

    /// The export leaves out the entries that do not open (`JournalRepository.unreadableCount`); its footer says so.
    @Test func exportFooterCountsUnreadableEntries() {
        #expect(SettingsCopy.exportFooter(unreadable: 0) == SettingsCopy.exportFooter)
        #expect(
            SettingsCopy.exportFooter(unreadable: 1)
                == SettingsCopy.exportFooter + " 1 entry cannot be read on this iPhone and is not in the export.")
        #expect(
            SettingsCopy.exportFooter(unreadable: 3)
                == SettingsCopy.exportFooter + " 3 entries cannot be read on this iPhone and are not in the export.")
    }

    @Test func appearanceStored() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model()
        #expect(model.appearance == .system)
        #expect(rig.stored.appearance == .system)

        model.appearance = .dark
        #expect(rig.stored.appearance == .dark)
        #expect(rig.model().appearance == .dark)
        #expect(Appearance.dark.colorScheme == .dark)
        #expect(Appearance.light.colorScheme == .light)
        #expect(Appearance.system.colorScheme == nil)
        // The window's style, which every screen and sheet follows.
        #expect(Appearance.dark.userInterfaceStyle == .dark)
        #expect(Appearance.light.userInterfaceStyle == .light)
        #expect(Appearance.system.userInterfaceStyle == .unspecified)
        #expect(Appearance.allCases.map { SettingsCopy.appearance($0) } == ["Same as iPhone", "Light", "Dark"])

        model.appearance = .system
        #expect(rig.stored.appearance == .system)
        // A stored value that is not an appearance reads as "Same as iPhone".
        rig.defaults.set("sepia", forKey: "oj.appearance")
        #expect(rig.stored.appearance == .system)
    }

    /// The habit start has one writer, the calendar: a start chosen in Settings shows in the open calendar at once.
    @Test func habitStartFromSettingsReachesTheCalendar() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        // 01:30 on the 19th: the journal day is still the 18th.
        let model = rig.model(currentDate: { RemindersTests.at("2026-12-19 01:30") })
        await model.unlock()
        let repository = try #require(model.repository)
        for day in ["2026-12-10", "2026-12-11", "2026-12-12"] {
            _ = try await repository.save(entry(day), original: nil)
        }
        let calendar = try #require(model.calendar)
        #expect(calendar.stats.start == CalendarDay("2026-12-10"))
        #expect(HabitStartSetting.text(calendar, locale: english) == "10 Dec 2026 (automatic)")
        // The picker goes up to today's journal day.
        #expect(HabitStartSetting.range(calendar).upperBound == EntryDay.date(from: "2026-12-18"))

        HabitStartSetting.choose(try #require(EntryDay.date(from: "2026-12-01")), on: calendar)
        #expect(model.calendar === calendar)
        #expect(calendar.habitStart == "2026-12-01")
        #expect(calendar.stats.start == CalendarDay("2026-12-01"))
        #expect(calendar.stats.daysToFill.contains(try #require(CalendarDay("2026-12-05"))))
        #expect(rig.stored.habitStart == "2026-12-01")
        #expect(HabitStartSetting.text(calendar, locale: english) == "1 Dec 2026")
        #expect(HabitStartSetting.date(calendar) == EntryDay.date(from: "2026-12-01"))

        // A day after today is never the start.
        HabitStartSetting.choose(try #require(EntryDay.date(from: "2026-12-19")), on: calendar)
        #expect(calendar.habitStart == "2026-12-01")

        HabitStartSetting.useAutomatic(on: calendar)
        #expect(calendar.habitStart == nil)
        #expect(calendar.stats.start == CalendarDay("2026-12-10"))
        #expect(rig.stored.habitStart == nil)
        #expect(HabitStartSetting.text(calendar, locale: english) == "10 Dec 2026 (automatic)")
    }

    @Test func habitStartWithoutEntriesIsAutomatic() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model(currentDate: { RemindersTests.at("2026-12-18 21:00") })
        await model.unlock()
        let calendar = try #require(model.calendar)
        #expect(HabitStartSetting.text(calendar, locale: english) == "Automatic")
        #expect(HabitStartSetting.date(calendar) == EntryDay.date(from: "2026-12-18"))
    }

    @Test func versionText() {
        #expect(
            SettingsCopy.version(info: ["CFBundleShortVersionString": "1.2", "CFBundleVersion": "34"])
                == "OpenJournal 1.2 (34)")
    }
}
