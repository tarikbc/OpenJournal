#if DEBUG
import Foundation
import OpenJournalCore
import Security

/// An in-memory server for tests and the `-uitest-memory` launch mode. It follows the wire rules of
/// `spec/FORMAT.md`: a revision must be greater than the stored one, an identical retry succeeds, and the
/// changes feed returns current rows by seq. It keeps one keyring, which it never replaces.
actor InMemoryJournalAPI: JournalAPI, KeyringServer {
    static let feedId = "00112233445566778899aabbccddeeff"

    private var rows: [UUID: Change] = [:]
    private var seq: Int64 = 0
    private var storedKeyring: Keyring?

    /// `seed`: sealed entries the server holds from the start (revision 1). `keyring`: the server's keyring.
    init(seed: [(id: UUID, blob: Data)] = [], keyring: Keyring? = nil) {
        for (index, item) in seed.enumerated() {
            rows[item.id] = Change(id: item.id, revision: 1, seq: Int64(index + 1), blob: item.blob)
        }
        seq = Int64(seed.count)
        storedKeyring = keyring
    }

    func keyring() async throws -> Keyring? { storedKeyring }

    func createKeyring(_ keyring: Keyring) async throws {
        guard storedKeyring == nil else { throw OpenJournalAPIError.exists }
        storedKeyring = keyring
    }

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        let changes = rows.values.filter { $0.seq > since }.sorted { $0.seq < $1.seq }
        return (changes, changes.last?.seq ?? since, Self.feedId)
    }

    /// The whole feed as one page, so there is no page boundary for `beforeNextPage`.
    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        let feed = try await allChanges(since: since, beforeNextPage: beforeNextPage)
        let page = ChangesPage(changes: feed.changes, cursor: feed.cursor, more: false, feedId: feed.feedId)
        return ([page], feed.feedId)
    }

    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        if let current = rows[id] {
            if revision == current.revision && blob == current.blob {
                return PutResult(seq: current.seq, feedId: Self.feedId)
            }
            if revision <= current.revision { throw OpenJournalAPIError.conflict(currentRevision: current.revision) }
        }
        seq += 1
        rows[id] = Change(id: id, revision: revision, seq: seq, blob: blob)
        return PutResult(seq: seq, feedId: Self.feedId)
    }
}

extension AppModel {
    /// A set-up app with a generated key and fake settings, in memory, for UI tests. Its photo library, Immich, place
    /// names, place search and location are the demo ones (`DemoPhotos`): no Photos or location prompt and no network.
    static func uitestMemory() -> AppModel {
        let vault = MemoryVault()
        let key = JournalKey.generate()
        try? vault.storeJournalKey(key)
        try? vault.store(DemoPairing.firstToken, for: .deviceToken)
        try? vault.store("uitest-immich-key", for: .immichAPIKey)
        let defaults = UserDefaults(suiteName: "oj.uitest.\(UUID().uuidString)") ?? .standard
        var config = AppConfig(defaults: defaults)
        config.serverURL = URL(string: "https://journal.example.test")
        config.immichURL = URL(string: "https://immich.example.test")
        let arguments = CommandLine.arguments
        // "-uitest-face-id-locked": Face ID is locked after too many tries. The unlock fails; the lock screen says so.
        let faceIDLocked = arguments.contains("-uitest-face-id-locked")
        if faceIDLocked { vault.failure = KeyVaultError.keychain(errSecAuthFailed) }
        // "-uitest-lock-after <seconds>": a short lock time, so a UI test can lock the journal from the background.
        if let index = arguments.firstIndex(of: "-uitest-lock-after"), index + 1 < arguments.count,
            let seconds = TimeInterval(arguments[index + 1])
        {
            config.lockAfter = seconds
        }
        // "-uitest-your-day": the editor's "Your day" card, not asked yet, on the demo Health, calendar and photo
        // places (`DemoYourDay`); the demo Health also takes the mood check-ins when Settings turns that on (in memory
        // only). Without it the card is off and has no Health or calendar, so the other UI tests do not change and no
        // UI test reads or writes this iPhone's Health or calendars.
        let yourDay = arguments.contains("-uitest-your-day")
        config.yourDay = yourDay ? .notAsked : .off
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("oj-uitest-\(UUID().uuidString)", isDirectory: true)
        // "-uitest-now <seconds since 1970>": a fixed wall clock for journal days (today, a new entry's day, the
        // calendar), so a UI test can pick the day and the hour (for example 00:40, before the day ends at 05:00).
        // The demo photos are on the same clock's journal day (`DemoPhotos.time`).
        var currentDate: () -> Date = Date.init
        if let fixed = DemoPhotos.fixedNow { currentDate = { fixed } }
        // "-uitest-demo-journal": the server holds a few demo entries (fake data, for screenshots).
        // "-uitest-habit-journal": about 850 short demo entries over three years (fake data, for the calendar).
        var seed = arguments.contains("-uitest-demo-journal") ? DemoJournal.sealed(key: key, now: currentDate()) : []
        if arguments.contains("-uitest-habit-journal") {
            seed += DemoJournal.sealed(DemoJournal.habit(now: currentDate()), key: key)
        }
        // "-uitest-mood-journal": two more demo entries for the mood suggestions, one that the fake model is sure of
        // ("gym") and one to check ("tired") (`DemoJournal.moodEntries`).
        if arguments.contains("-uitest-mood-journal") {
            seed += DemoJournal.sealed(DemoJournal.moodEntries(now: currentDate()), key: key)
        }
        // "-uitest-sync-notices": the first sync makes a conflict copy, finds an entry sealed with another key, and the
        // server refuses one entry (`DemoSyncNotices`).
        let syncNotices = arguments.contains("-uitest-sync-notices")
        if syncNotices {
            seed += DemoSyncNotices.serverSeed(key: key, now: currentDate())
            DemoSyncNotices.prepareStore(at: directory, key: key, now: currentDate())
        }
        // The server's keyring and this iPhone's copy ("-uitest-keyring-…", `DemoKeyring`).
        let keyrings = DemoKeyring(arguments: arguments, key: key, config: &config)
        let memory = InMemoryJournalAPI(seed: seed, keyring: keyrings.onServer)
        let keyringServer: any KeyringServer = keyrings.isOffline ? OfflineKeyringServer() : memory
        let api: any JournalAPI = syncNotices ? RejectingJournalAPI(memory, refusing: DemoSyncNotices.refused) : memory
        // "-uitest-unpaired": the server refuses this iPhone's first token; Pair again gives a new one (`DemoPairing`).
        let unpaired = arguments.contains("-uitest-unpaired")
        let thumbnails = ThumbnailStore(
            directory: FileManager.default.temporaryDirectory
                .appendingPathComponent("oj-uitest-thumbnails-\(UUID().uuidString)", isDirectory: true))
        let library = LibraryPhotos(
            library: DemoPhotoLibrary(),
            cacheFile: FileManager.default.temporaryDirectory
                .appendingPathComponent("oj-uitest-checksums-\(UUID().uuidString).json"))
        // Reminders: in-memory notifications (no system prompt; "-uitest-notifications-off" = denied) and a marker in
        // a temporary folder. "-uitest-widget-marker": the real marker in the App Group instead, so the widgets show
        // the demo journal's days and streak (for screenshots).
        let notifications = DemoNotifications(
            status: arguments.contains("-uitest-notifications-off") ? .denied : .authorized)
        let marker = arguments.contains("-uitest-widget-marker")
            ? HabitMarker.app()
            : HabitMarker(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("oj-uitest-reminders-\(UUID().uuidString)", isDirectory: true))
        // Settings' Immich check and the Immich key check go to the demo Immich too.
        let immichSession = DemoImmich.session()
        // Settings › Export as Markdown: "-uitest-export-hold" waits 5 seconds before the zip (to see "Preparing
        // export…"); "-uitest-export-fails" fails there.
        let holdsExport = arguments.contains("-uitest-export-hold")
        let failsExport = arguments.contains("-uitest-export-fails")
        let exportPause: @Sendable () async throws -> Void = {
            if holdsExport { try await Task.sleep(for: .seconds(5)) }
            if failsExport { throw CocoaError(.fileWriteUnknown) }
        }
        // One demo Health reads and writes, as the app's one `HealthKitReader`.
        let demoHealth = yourDay ? DemoHealth() : nil
        // "-uitest-voice <phrases>": the editor's microphone button on the fake transcriber, which plays the phrases
        // (`FakeTranscriber`), with no permission prompt and a fixed language menu. Without it: no microphone button.
        let voice = FakeTranscriber.script(from: arguments).map { FakeTranscriber(phrases: $0) }
        // "-uitest-mood-ai" (and "-uitest-mood-ai-off", "-uitest-mood-ai-slow"): mood suggestions from the fake model
        // (`FakeMoodInferrer`). Without it: no mood model, so no "Suggest moods".
        let moodInferrer = FakeMoodInferrer.from(arguments: arguments)
        return AppModel(
            vault: vault, config: config, storeDirectory: directory,
            makeAPI: { _, token in unpaired && token == DemoPairing.firstToken ? DemoPairing.RefusingAPI() : api },
            makeKeyringServer: { _, _ in keyringServer },
            makeSetupServer: { _, _ in DemoPairing.Server(keyrings: memory) },
            immichProbe: { ImmichClient(baseURL: $0, apiKey: $1, session: immichSession) }, thumbnails: thumbnails,
            library: library, placeNames: PlaceNames(naming: DemoPlaceNaming()), placeSearch: DemoPlaceSearch(),
            location: DemoLocation(), mediaSession: DemoImmich.session(), biometryLockedOut: { faceIDLocked },
            currentDate: currentDate, notifications: notifications, marker: marker, exportPause: exportPause,
            health: demoHealth, calendarEvents: yourDay ? DemoCalendar() : nil,
            dayPlaces: yourDay ? DemoDayPlaces() : nil, moodWriter: demoHealth, transcriber: voice,
            voiceLanguages: .fixed([Locale(identifier: "en_US"), Locale(identifier: "pt_BR")]),
            voicePermissions: { true }, moodInferrer: moodInferrer)
    }

    /// "-uitest-reminder-tap <yyyy-MM-dd>": a tap on the reminder for that day at launch, as when a reminder opens the
    /// app (through `NotificationRouter`, before the unlock).
    static func uitestReminderTap() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "-uitest-reminder-tap"), index + 1 < arguments.count else { return }
        NotificationRouter.shared.handle(userInfo: [NotificationRouter.dayKey: arguments[index + 1]])
    }
}
#endif
