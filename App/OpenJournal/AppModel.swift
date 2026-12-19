import Foundation
import Observation
import OpenJournalCore
import SwiftUI
import UIKit
import WidgetKit

/// The app's top-level state: which screen shows, the lock, and the journal repository.
///
/// One `LocalStore` lives for the whole process (the store deletes unreferenced files when it opens, so a second
/// instance on the same directory is a bug). The `SyncEngine` on it lives until Pair again stores a new token
/// (`replacePairing`). Only the `JournalRepository`, which holds the key, is made on unlock and dropped on lock. The
/// journal locks when the iPhone locks (protected data becomes unavailable), and after `lockAfter` in the background.
/// Nothing here logs entry text, keys or tokens.
@MainActor @Observable
final class AppModel {
    enum Screen: Equatable { case setup, locked, journal }

    private(set) var screen: Screen = .locked
    /// The setup flow shown while `screen == .setup`.
    private(set) var setupFlow: SetupFlow?
    /// Set while the lock screen's "Use recovery key" flow is open.
    private(set) var recoveryFlow: SetupFlow?
    let lock: AppLock
    private(set) var repository: JournalRepository?
    /// True whenever the app is not active: the root view hides everything for the app switcher snapshot.
    private(set) var isCovered = true
    /// The scene is `.active` (`scenePhase`). A day asked for while it is not (a widget link or a reminder tap that
    /// arrives before `.active`) waits until the lock decided at `.active`. Until the first scene phase it counts as
    /// active: at launch the journal is locked, so such a day waits for Face ID anyway.
    @ObservationIgnored private var sceneIsActive = true
    /// The last `sync()` error, or `nil` after a good sync. Drives `syncNote`.
    private(set) var lastSyncError: Error?
    /// When the last sync with no error ended (`currentDate`), for Settings' "Synced …". Nil before the first one.
    private(set) var lastSyncedAt: Date?
    /// Settings › Appearance. The root view applies it, the lock screen included. Stored at once.
    var appearance: Appearance {
        didSet { config.appearance = appearance }
    }
    /// Bumped when the lock screen should start a Face ID prompt again.
    private(set) var unlockRequest = 0
    /// A short message for a failure the user can read (never entry text or secrets).
    var errorMessage: String?
    /// The latest sync task started.
    private(set) var syncTask: Task<Void, Never>?
    /// Immich pictures and videos for the views. Made at the first unlock; nil without an Immich address or key. It
    /// asks Immich's selector for the address on every request.
    private(set) var media: ImmichMedia?
    /// Immich thumbnails and previews, for the life of the process. Its memory half is emptied on every lock.
    @ObservationIgnored let thumbnails: ThumbnailStore
    /// The open video players. The lock stops them all, so no request with the Immich key goes out after it.
    @ObservationIgnored let videoPlayback = VideoPlayback()
    /// Photos still on this iPhone: the pictures of pending links, checksums, Today's photos.
    @ObservationIgnored let library: LibraryPhotos
    /// Place names for photo points (Today's photos), one lookup at a time. Its memory cache is emptied on every lock.
    @ObservationIgnored let placeNames: PlaceNames
    /// The map pictures of the timeline and the reading view, in memory only; emptied on every lock.
    @ObservationIgnored let mapSnapshots = MapSnapshots()
    /// The running pending-link run (`resolvePending()`), if any. `lockNow()` cancels it.
    @ObservationIgnored private(set) var resolveTask: Task<Void, Never>?
    /// Place search for the editor's Place sheet (Apple Maps).
    @ObservationIgnored let placeSearch: any PlaceSearching
    /// This iPhone's location for "Current location" (asked only on that tap).
    @ObservationIgnored let location: any CurrentLocating
    /// The editor open now, if any (`editorOpened`). The device lock saves it first (N1); the pending-link resolver
    /// leaves its entry alone.
    @ObservationIgnored private(set) weak var openDraft: (any OpenEditorDraft)?
    /// How long the device lock waits for the open editor's save before it locks anyway (N1).
    @ObservationIgnored var draftSaveTimeout: Duration = .seconds(2)
    /// The device lock that waits for the open editor's save (`deviceWillLock()`).
    @ObservationIgnored private(set) var pendingLock: Task<Void, Never>?
    /// Background time from iOS for the saves after the app leaves the foreground and for the N1 wait.
    @ObservationIgnored let backgroundTime: any BackgroundTime
    /// The open editor's save when the app left the foreground (`saveOpenDraft()`).
    @ObservationIgnored private(set) var draftSaveTask: Task<Void, Never>?

    @ObservationIgnored private let vault: KeyVault
    @ObservationIgnored private(set) var config: AppConfig
    @ObservationIgnored private let storeDirectory: URL
    @ObservationIgnored private let makeAPI: @Sendable (URL, String) -> any JournalAPI
    /// Immich for Settings' status check and the Immich key check (read only: a version, then an asset search).
    @ObservationIgnored private let immichProbe: @Sendable (URL, String) -> ImmichProbe
    @ObservationIgnored private let endpoints: EndpointFactory
    /// Pick the server's and Immich's home or away address. Made once from the stored addresses and pairing; the
    /// Addresses sheet changes their home addresses.
    @ObservationIgnored private(set) var serverSelector: EndpointSelector?
    @ObservationIgnored private(set) var immichSelector: EndpointSelector?
    @ObservationIgnored private var networkMonitor: NetworkMonitor?
    /// Advanced on every network change and every return from the background: a home choice from before is dropped.
    @ObservationIgnored let network: NetworkGeneration
    @ObservationIgnored private(set) var store: LocalStore?
    @ObservationIgnored private var engine: SyncEngine?
    @ObservationIgnored private var wasBackgrounded = false
    @ObservationIgnored private var isOpening = false
    /// Every sync task that is still running (unlock, after a save, pull to refresh). `lockNow()` cancels all.
    @ObservationIgnored private var syncTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var deviceLockObservation: NotificationObservation?
    @ObservationIgnored private var memoryWarningObservation: NotificationObservation?
    @ObservationIgnored private let mediaSession: URLSession?
    @ObservationIgnored private var resolveTaskID: UUID?
    /// A sync finished while a pending-link run was running: run once more after it.
    @ObservationIgnored private var resolveAgain = false
    /// A pending-link run left the open editor's entry alone: run again when the editor closes.
    @ObservationIgnored private var resolveAfterEditorCloses = false
    @ObservationIgnored private var pendingLockID: UUID?
    /// Background time held for the whole N1 wait; `lockNow()` ends it.
    @ObservationIgnored private var lockHold: BackgroundHold?
    /// The entry the editor had open when the journal locked: it opens again after the unlock.
    @ObservationIgnored private var resumeEntryID: UUID?
    /// The calendar and the streaks. Made at unlock and dropped on lock, like the repository it reads.
    private(set) var calendar: CalendarModel?
    /// A journal day to open (`open(day:)`) that the timeline has not shown yet. It shows when no sheet is up.
    private(set) var habitRoute: JournalRoute?
    /// The day of `habitRoute`: the lock turns a route not yet shown back into a waiting day.
    @ObservationIgnored private var habitRouteDay: DayRequest?
    /// A day asked for while the journal was locked or the app was not active: it opens at `.active` while the journal
    /// is still open, else after the unlock; on the same journal day only.
    @ObservationIgnored private var pendingDay: DayRequest?
    /// The wall clock for journal days (today, a new entry's day, Today's photos, the calendar, the reminders). `now`
    /// is the lock's.
    @ObservationIgnored let currentDate: () -> Date
    /// The reminder settings (Settings › Journal › Reminders). Made at unlock and dropped on lock, like the calendar.
    private(set) var reminders: RemindersModel?
    /// On-device search over the open journal. Made at unlock; the lock clears it (query, results, index) and drops it.
    private(set) var search: SearchModel?
    /// Where the journal's Immich photos were taken (the maps), read through the media layer. Made at unlock; the lock
    /// clears it and drops it.
    private(set) var photoPositions: PhotoPositions?
    /// The Stats page's numbers, in memory only. Made at unlock; the lock clears it and drops it.
    private(set) var stats: StatsModel?
    /// The calendar's "Week in review" card, in memory only. Made at unlock (and again by `refreshWeekReview()`); the
    /// lock clears it (also for a page that still holds it) and drops it.
    private(set) var weekReview: WeekReviewModel?
    /// The templates for new entries, read from `templates.oj` in the store folder (sealed with the journal key). Made
    /// and read at unlock; the lock clears it (also for a Settings page that still holds it) and drops it.
    private(set) var templates: TemplatesModel?
    /// "Suggest moods" (Stats › Moods, Settings › Journal): the run over past entries and its review list, in memory
    /// only. Made at unlock when the app has a mood model; the lock clears it (also for a page that still holds it) and
    /// drops it.
    private(set) var moodSuggestions: MoodSuggestionRun?
    /// The Done line on the timeline: the model's mood for the entry that Done just saved; nil when none shows.
    private(set) var moodDoneLine: MoodDoneOffer?
    /// The entries the Done line asked the model about since the unlock (`offerMood(after:)`), and the ones the mood
    /// sheet showed a suggestion for (`markMoodOffered`): each one at most once. In memory only; the lock clears it.
    @ObservationIgnored private(set) var offeredMoodEntries: Set<UUID> = []
    /// The Done line's question to the model, while it runs (tests wait for it). Only one runs: a new Done's question,
    /// an editor that opens and the lock cancel it.
    @ObservationIgnored private(set) var moodDoneTask: Task<Void, Never>?
    /// How long the Done line shows when it is not tapped.
    @ObservationIgnored var moodDoneLineTime: Duration = .seconds(10)
    /// How long the Done line shows while VoiceOver runs.
    @ObservationIgnored var moodDoneLineVoiceOverTime: Duration = .seconds(30)
    /// VoiceOver runs now (a fake in tests).
    @ObservationIgnored var isVoiceOverRunning: @MainActor () -> Bool = { UIAccessibility.isVoiceOverRunning }
    /// The iPhone's local notifications (a fake in tests).
    @ObservationIgnored let notifications: any NotificationScheduling
    /// The plain day marker that the bedtime check and the widgets read (journal days and the streak, no entry
    /// content). The lock never deletes it.
    @ObservationIgnored let marker: HabitMarker
    /// Asks WidgetKit for new widget timelines (`WidgetCenter`; a counter in tests).
    @ObservationIgnored private let reloadWidgets: @MainActor () -> Void
    /// The latest reschedule of the reminders (`entriesChanged()`). Each one runs after the one before it.
    @ObservationIgnored private(set) var reminderTask: Task<Void, Never>?
    /// A Keychain read threw in `route()` (the iPhone was not unlocked yet after a restart, for example in a background
    /// launch for the bedtime check): the app stays locked and routes again at the next `.active` or unlock.
    @ObservationIgnored private(set) var needsRoute = false
    /// The server's keyring: kept, put back when the server lost it, and checked with a typed recovery key.
    let keyrings: KeyringKeeper
    @ObservationIgnored private let makeKeyringServer: @Sendable (URL, String) -> any KeyringServer
    /// The server for Settings › Pair again: the pairing, then the keyring with the new token.
    @ObservationIgnored private let makeSetupServer: @Sendable (URL, String?) -> any SetupServer
    /// The keyring was read after a good sync of this unlock. Later syncs read it again only after a restore.
    @ObservationIgnored private var keyringChecked = false
    /// Set while `replacePairing` runs: no unlock until the old syncs ended and the new pairing is stored.
    @ObservationIgnored private var isReplacingPairing = false
    /// `replacePairing` waits here while an unlock opens the journal on the old engine (`unlocked()` resumes them).
    @ObservationIgnored private var openWaiters: [CheckedContinuation<Void, Never>] = []
    /// The unlock's step after the load, before the journal shows (tests hold it there). Nil in the app.
    @ObservationIgnored private let openPause: (@Sendable () async -> Void)?
    /// The running Settings › Check recovery key, which holds the journal key and the typed key: the lock stops it.
    @ObservationIgnored private var recoveryCheck: Task<KeyringKeeper.CheckResult, Never>?
    /// Where Settings' Markdown export writes (`ExportModel`). The lock and the launch delete every export in it.
    @ObservationIgnored let exportDirectory: URL
    /// The export's step before its zip (tests and the demo journal hold or fail it there).
    @ObservationIgnored private let exportPause: @Sendable () async throws -> Void
    /// The export Settings shows, while it holds it: the lock stops it.
    @ObservationIgnored private weak var export: ExportModel?
    /// Apple Health and the calendars for the editor's "Your day" card: one reader each for the life of the app (one
    /// `HKHealthStore`, one `EKEventStore`, made on its first use). Nothing is asked until the card asks. Nil: not on
    /// this iPhone.
    @ObservationIgnored private let health: (any HealthReading)?
    /// Writes the mood check-ins saved with Done to Apple Health, when Settings › Your day › "Save moods to Apple
    /// Health" is on: by default the same `HealthKitReader` as `health` (one `HKHealthStore`). Nil: not on this iPhone.
    @ObservationIgnored private let moodWriter: (any MoodHealthWriting)?
    @ObservationIgnored private let calendarEvents: (any CalendarReading)?
    /// The places of a day's photos for the card; nil: from `library` and Immich (`PhotoDayPlaces`).
    @ObservationIgnored private let dayPlaces: (any DayPlaceFinding)?
    /// The last "Your day" card made, while an editor holds it: its editor's closing and the lock clear it.
    @ObservationIgnored private weak var yourDay: YourDayModel?
    /// Speech to text for the editor's voice panel: one for the life of the app (one run at a time). Nil: no
    /// microphone button (by default where `SpeechTranscriber` does not run on this iPhone).
    @ObservationIgnored private let transcriber: (any VoiceTranscribing)?
    /// The voice panel's language menu, and its permission prompt (asked at the first tap on the microphone button).
    @ObservationIgnored private let voiceLanguages: VoiceLanguages
    @ObservationIgnored private let voicePermissions: @Sendable () async -> Bool
    /// Where the voice panel hears of audio interruptions.
    @ObservationIgnored private let notificationCenter: NotificationCenter
    /// The last voice panel made, while an editor holds it: the lock, the iPhone's lock and the editor's closing stop
    /// it at once (nothing more goes into the entry); leaving the foreground stops it as Stop does.
    @ObservationIgnored private weak var voicePanel: VoicePanelModel?
    /// Apple's on-device model for mood suggestions (a fake in tests and UI tests). Nil: no "Suggest moods".
    @ObservationIgnored private let moodInferrer: (any MoodInferring)?
    /// Keeps the screen from locking by itself while a mood suggestion run is active and its page shows
    /// (`isIdleTimerDisabled`).
    @ObservationIgnored private let keepAwake: @MainActor (Bool) -> Void

    init(
        vault: KeyVault,
        config: AppConfig,
        storeDirectory: URL = AppModel.defaultStoreDirectory,
        makeAPI: @escaping @Sendable (URL, String) -> any JournalAPI = { OpenJournalClient(baseURL: $0, token: $1) },
        makeKeyringServer: @escaping @Sendable (URL, String) -> any KeyringServer = {
            OpenJournalClient(baseURL: $0, token: $1)
        },
        makeSetupServer: @escaping @Sendable (URL, String?) -> any SetupServer = {
            OpenJournalClient(baseURL: $0, token: $1)
        },
        immichProbe: @escaping @Sendable (URL, String) -> ImmichProbe = { ImmichClient(baseURL: $0, apiKey: $1) },
        endpoints: EndpointFactory = EndpointFactory(),
        network: NetworkGeneration = NetworkGeneration(),
        thumbnails: ThumbnailStore = ThumbnailStore(),
        library: LibraryPhotos = LibraryPhotos(),
        placeNames: PlaceNames = PlaceNames(naming: MapKitPlaceNaming()),
        placeSearch: any PlaceSearching = MapKitPlaceSearch(),
        location: (any CurrentLocating)? = nil,
        backgroundTime: (any BackgroundTime)? = nil,
        mediaSession: URLSession? = nil,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        biometryLockedOut: @escaping @Sendable () -> Bool = AppLock.isBiometryLockedOut,
        currentDate: @escaping () -> Date = Date.init,
        notificationCenter: NotificationCenter = .default,
        notifications: any NotificationScheduling = SystemNotifications(),
        marker: HabitMarker = .app(),
        reloadWidgets: @escaping @MainActor () -> Void = { WidgetCenter.shared.reloadAllTimelines() },
        exportDirectory: URL = FileManager.default.temporaryDirectory,
        exportPause: @escaping @Sendable () async throws -> Void = {},
        openPause: (@Sendable () async -> Void)? = nil,
        health: (any HealthReading)? = HealthKitReader.available(),
        calendarEvents: (any CalendarReading)? = EventKitReader(),
        dayPlaces: (any DayPlaceFinding)? = nil,
        moodWriter: (any MoodHealthWriting)? = nil,
        transcriber: (any VoiceTranscribing)? = SpeechAnalyzerTranscriber.available(),
        voiceLanguages: VoiceLanguages = .speech,
        voicePermissions: @escaping @Sendable () async -> Bool = { await VoicePermissions.request() },
        moodInferrer: (any MoodInferring)? = FoundationModelsMoodInferrer(),
        keepAwake: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }
    ) {
        self.vault = vault
        self.moodInferrer = moodInferrer
        self.keepAwake = keepAwake
        self.transcriber = transcriber
        self.voiceLanguages = voiceLanguages
        self.voicePermissions = voicePermissions
        self.notificationCenter = notificationCenter
        self.health = health
        // Nil: the reader writes too (`HealthKitReader` is both), so the app keeps one `HKHealthStore`.
        self.moodWriter = moodWriter ?? (health as? any MoodHealthWriting)
        self.calendarEvents = calendarEvents
        self.dayPlaces = dayPlaces
        self.exportDirectory = exportDirectory
        self.exportPause = exportPause
        self.openPause = openPause
        // A plain export from before (the app ended while it was open) never outlives the launch.
        ExportModel.sweep(in: exportDirectory)
        self.currentDate = currentDate
        self.notifications = notifications
        self.marker = marker
        self.reloadWidgets = reloadWidgets
        self.config = config
        appearance = config.appearance
        self.storeDirectory = storeDirectory
        self.makeAPI = makeAPI
        self.makeKeyringServer = makeKeyringServer
        self.makeSetupServer = makeSetupServer
        // The keeper calls the server on this model's selector; `owner` holds this model once it exists.
        let owner = Owner()
        keyrings = KeyringKeeper(config: config) {
            guard let model = owner.model else { throw KeyVaultError.notFound }
            return try model.keyringEndpoint()
        }
        self.immichProbe = immichProbe
        self.endpoints = endpoints
        self.network = network
        self.thumbnails = thumbnails
        self.library = library
        self.placeNames = placeNames
        self.placeSearch = placeSearch
        self.location = location ?? DeviceLocation()
        self.backgroundTime = backgroundTime ?? SystemBackgroundTime()
        self.mediaSession = mediaSession
        self.lock = AppLock(vault: vault, now: now, biometryLockedOut: biometryLockedOut)
        lock.lockAfter = Self.clampedLockAfter(config.lockAfter)
        owner.model = self
        route()
        // The iPhone locks: save the open editor's draft, then drop the key and the decrypted entries now, not at the
        // next foreground.
        deviceLockObservation = NotificationObservation(
            center: notificationCenter, name: UIApplication.protectedDataWillBecomeUnavailableNotification
        ) { [weak self] in
            self?.deviceWillLock()
        }
        memoryWarningObservation = NotificationObservation(
            center: notificationCenter, name: UIApplication.didReceiveMemoryWarningNotification
        ) { [weak self] in
            self?.thumbnails.clearMemory()
            self?.mapSnapshots.clear()
        }
    }

    static var defaultStoreDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("OpenJournal", isDirectory: true)
    }

    /// NaN, infinite or negative -> 60 seconds; more than an hour -> an hour.
    static func clampedLockAfter(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite, value >= 0 else { return 60 }
        return min(value, 3600)
    }

    // MARK: Routing

    /// Picks the screen from what is stored. A half-finished setup resumes where it stopped. Setup never offers a
    /// new journal while the store folder holds data: a new key would never open those entries.
    ///
    /// A secret that cannot be read now (the read throws: before the first unlock after a restart, as in a background
    /// launch for the bedtime check) is not a missing one: the app stays locked, never shows setup, and routes again
    /// at the next `.active` or unlock. Only a secret that is not stored (nil) or empty leads to setup.
    func route() {
        needsRoute = false
        let token: String?
        let immichKey: String?
        do {
            token = try vault.secret(.deviceToken)
            immichKey = try vault.secret(.immichAPIKey)
        } catch {
            needsRoute = true
            setupFlow = nil
            screen = .locked
            return
        }
        // The Keychain reads, so the iPhone was unlocked since its restart and UserDefaults reads too: a process that
        // started before (a background launch) read these as their defaults.
        lock.lockAfter = Self.clampedLockAfter(config.lockAfter)
        if appearance != config.appearance { appearance = config.appearance }
        let hasToken = token.map { !$0.isEmpty } ?? false
        let hasImmichKey = immichKey.map { !$0.isEmpty } ?? false
        let start: SetupFlow.Step?
        if config.serverURL == nil || !hasToken {
            start = .server
        } else if config.immichURL == nil || !hasImmichKey {
            start = .immich
        } else if !vault.hasJournalKey() {
            start = .restore
        } else {
            start = nil
        }
        if let start {
            setupFlow = SetupFlow(
                start: start, allowsNewJournal: !LocalStore.holdsData(in: storeDirectory), vault: vault, config: config,
                endpoints: endpoints, network: network)
            screen = .setup
        } else {
            setupFlow = nil
            screen = .locked
        }
    }

    /// The setup flow reached `.done`.
    func setupFinished() {
        setupFlow = nil
        screen = .locked
        unlockRequest += 1
    }

    func beginRecovery() {
        recoveryFlow = SetupFlow(
            start: .restore, allowsNewJournal: false, vault: vault, config: config, endpoints: endpoints, network: network)
    }

    func cancelRecovery() { recoveryFlow = nil }

    /// The recovery flow stored a new key in the Keychain: close it and unlock.
    func recoveryFinished() async {
        recoveryFlow = nil
        await unlock()
    }

    // MARK: Lock

    /// Reads the key (Face ID), opens the repository, loads, then syncs in the background.
    func unlock() async {
        // No Face ID prompt behind the recovery cover.
        guard screen == .locked, repository == nil, recoveryFlow == nil, !isReplacingPairing else { return }
        // The Keychain could not be read at launch: pick the screen first (it may be setup).
        if needsRoute {
            route()
            // Still unreadable while the app is in front: the lock screen says so (the app stays locked).
            if needsRoute { lock.keychainUnreadable() }
            guard screen == .locked, !needsRoute else { return }
        }
        guard await lock.unlock() else { return }
        await unlocked()
    }

    /// Runs after `lock` holds the key.
    func unlocked() async {
        guard let key = lock.key, lock.state == .unlocked, repository == nil, !isOpening else { return }
        isOpening = true
        defer {
            isOpening = false
            // A Pair again that waited for this open goes on now.
            let waiters = openWaiters
            openWaiters = []
            waiters.forEach { $0.resume() }
        }
        lastSyncError = nil
        keyringChecked = false
        do {
            let engine = try makeEngineIfNeeded()
            makeMediaIfNeeded()
            guard let store else { return }
            let repository = JournalRepository(store: store, engine: engine, key: key)
            try await repository.load()
            // The templates are read before the journal shows, so a new entry opened at once starts with the default.
            let templates = TemplatesModel(directory: storeDirectory, key: key, config: config)
            await templates.load()
            if let openPause { await openPause() }
            // A lock during the load wins.
            guard lock.state == .unlocked, self.repository == nil else {
                repository.close()
                templates.clear()
                return
            }
            self.repository = repository
            // The journal is open: Immich requests may start again.
            media?.open()
            calendar = CalendarModel(repository: repository, config: config, now: currentDate)
            reminders = RemindersModel(
                config: config, center: notifications, marker: marker, now: currentDate,
                onChange: { [weak self] in self?.entriesChanged() })
            search = SearchModel(repository: repository)
            stats = StatsModel(
                repository: repository, habitStart: { [weak self] in self?.calendar?.habitStart }, now: currentDate)
            weekReview = makeWeekReview(repository)
            self.templates = templates
            moodSuggestions = makeMoodSuggestions(repository)
            photoPositions = PhotoPositions(source: media?.endpoint)
            screen = .journal
            observeEntries(of: repository)
            entriesChanged(unlocking: true)
            openWaitingDay()
            startSync()
        } catch {
            lock.lock()
            errorMessage = "Could not open your journal on this iPhone."
        }
    }

    /// The iPhone is locking (N1): the microphone and the mood model stop at once; the open editor's draft is saved
    /// first, then the journal locks. The lock waits for that save at most `draftSaveTimeout`; with nothing to save, it
    /// locks at once. The wait holds background time from iOS, so a suspension cannot leave the key in memory; if iOS
    /// ends that time first, the journal locks then.
    func deviceWillLock() {
        // The microphone goes off now, and nothing more goes into the entry while it saves.
        voicePanel?.close()
        // The mood model stops now too: a "Suggest moods" run asks and saves nothing more, and the Done line's question
        // is cancelled.
        stopMoodSuggestions()
        guard pendingLock == nil else { return }
        guard let draft = openDraft, draft.hasChangesToKeep, repository != nil, lock.state == .unlocked else {
            lockNow()
            return
        }
        let id = UUID()
        pendingLockID = id
        lockHold = BackgroundHold(backgroundTime, name: "OpenJournal: save the open entry, then lock") {
            [weak self] in
            guard let self, self.pendingLockID == id else { return }
            self.lockNow()
        }
        let timeout = draftSaveTimeout
        pendingLock = Task { [weak self] in
            let save = Task { @MainActor in try? await draft.save() }
            _ = await Deadline.value(of: save, within: timeout)
            guard let self, self.pendingLockID == id else { return }
            self.lockNow()
        }
    }

    func lockNow() {
        // Listening stops first, without a wait: the transcriber's stop turns the microphone off, and the panel puts
        // nothing more into the entry, not even a phrase that finishes after this.
        voicePanel?.close()
        voicePanel = nil
        pendingLock = nil
        pendingLockID = nil
        // The editor goes away with the journal; its entry opens again after the unlock. A second lock with no editor
        // open keeps the entry of the first.
        if let openDraft { resumeEntryID = openDraft.entryID }
        openDraft = nil
        resolveAfterEditorCloses = false
        lock.lock()
        // Stop a running sync and drop the key and the decrypted entries now. The sync that is already
        // waiting on the server ends without loading (the repository is closed).
        syncTasks.values.forEach { $0.cancel() }
        syncTasks = [:]
        syncTask = nil
        // A running recovery-key check stops: it uploads nothing and keeps no keyring after the lock.
        recoveryCheck?.cancel()
        recoveryCheck = nil
        resolveTask?.cancel()
        resolveTask = nil
        resolveTaskID = nil
        resolveAgain = false
        repository?.close()
        repository = nil
        calendar = nil
        // The day marker stays: the bedtime check reads it while the journal is locked.
        reminders = nil
        // The search's query, results and index go too, also from a view that still holds the model.
        search?.clear()
        search = nil
        // The stats go too, also from a page that still holds the model.
        stats?.clear()
        stats = nil
        // The week in review goes too, also from a page that still holds the model.
        weekReview?.clear()
        weekReview = nil
        // The templates and the key in their model go too, also from a Settings page that still holds it.
        templates?.clear()
        templates = nil
        // A mood suggestion run stops at once (no more model calls or saves), its review list goes, and the screen may
        // lock by itself again; also for a page that still holds it. The Done line's question stops and its line goes;
        // after the next unlock each entry may be offered again.
        stopMoodSuggestions()
        moodSuggestions = nil
        offeredMoodEntries.removeAll()
        // The photo points go too, also from a page that still holds the store.
        photoPositions?.clear()
        photoPositions = nil
        // A day not shown yet waits for the next unlock; its route is chosen again from the entries then.
        if habitRoute != nil, let habitRouteDay { pendingDay = habitRouteDay }
        habitRoute = nil
        habitRouteDay = nil
        // Decoded pictures go too. The files in Caches/thumbnails stay (protected while the iPhone is locked).
        thumbnails.clearMemory()
        // No request with the Immich key starts after this, also from a view that has not gone away yet.
        media?.close()
        videoPlayback.stopAll()
        // Photo points looked up for place names go too, and the map pictures of the entries' places.
        placeNames.clear()
        mapSnapshots.clear()
        // The Markdown export: a running one stops, and every export file goes.
        export?.finished()
        ExportModel.sweep(in: exportDirectory)
        // The "Your day" card: a running load stops and the day's data goes, also from an editor that still holds it.
        yourDay?.clear()
        yourDay = nil
        if screen == .journal { screen = .locked }
        // The N1 wait is over: give the background time back.
        lockHold?.end()
        lockHold = nil
    }

    func scenePhase(_ phase: ScenePhase) {
        isCovered = phase != .active
        sceneIsActive = phase == .active
        // The microphone is never on in the background. As with Stop, the last finished phrase still goes in: before
        // the save below, which waits for it.
        if phase == .background { voicePanel?.stopWithoutWaiting() }
        if phase != .active { saveOpenDraft() }
        switch phase {
        case .background:
            wasBackgrounded = true
            lock.didEnterBackground()
        case .active:
            // The iPhone may be on another network now: no home choice from before the background is used.
            if wasBackgrounded { network.advance() }
            lock.willEnterForeground()
            if lock.state == .locked, screen == .journal { lockNow() }
            if needsRoute, screen == .locked, repository == nil { route() }
            calendar?.refreshToday()
            // A day asked for while the app was not active opens now, after the lock decision: at once while the
            // journal is still open, after Face ID when it just locked.
            openWaitingDay()
            if wasBackgrounded {
                wasBackgrounded = false
                // Locked: Face ID is asked again. Still open (back before `lockAfter`): sync now (2a M13).
                if screen == .locked {
                    unlockRequest += 1
                } else if repository != nil, lock.state == .unlocked {
                    startSync()
                }
            }
        default:
            break
        }
    }

    // MARK: Sync

    /// The note above the list after a failed sync.
    enum SyncNote: Equatable {
        /// The server could not be reached.
        case offline
        /// The server refused this iPhone's token (revoked, or restored from a snapshot taken before it paired).
        case unpaired

        var text: String {
            switch self {
            case .offline: "Offline"
            case .unpaired: SetupFlow.unpairedMessage
            }
        }

        var systemImage: String {
            switch self {
            case .offline: "wifi.slash"
            case .unpaired: "exclamationmark.triangle"
            }
        }
    }

    var syncNote: SyncNote? {
        guard let lastSyncError else { return nil }
        return (lastSyncError as? OpenJournalAPIError) == .unauthorized ? .unpaired : .offline
    }

    /// Starts a tracked sync in the background. `lockNow()` cancels every tracked sync. After the sync, pending links
    /// are resolved (`resolvePending()`) unless `resolvesPending` is false.
    @discardableResult
    func startSync(resolvesPending: Bool = true) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { [weak self] in
            await self?.runSync(resolvesPending: resolvesPending)
            self?.syncTasks[id] = nil
        }
        syncTasks[id] = task
        syncTask = task
        return task
    }

    /// Pull to refresh: runs a tracked sync and waits for it.
    func refresh() async {
        await startSync().value
    }

    private func runSync(resolvesPending: Bool) async {
        guard let repository else { return }
        let error = await repository.sync()
        guard self.repository === repository else { return }
        lastSyncError = error is CancellationError ? nil : error
        if error == nil { lastSyncedAt = currentDate() }
        // Immich may be reachable when the server is not: resolve after a failed sync too.
        if resolvesPending, !Task.isCancelled { resolvePending() }
        // The server's keyring: after the first good sync of each unlock, and after a sync that found it restored.
        if error == nil, !Task.isCancelled, !keyringChecked || repository.lastSync?.restored == true {
            keyringChecked = true
            await keyrings.ensureOnServer()
        }
    }

    // MARK: Pending links

    /// Links the photos that were still on this iPhone to their Immich assets (`PendingResolver`), through the media
    /// layer's Immich access. One run at a time: a call during a run asks for one more run after it. When the run
    /// saved entries, a sync pushes them (and does not start another run).
    func resolvePending() {
        guard let repository, let media, lock.state == .unlocked else { return }
        guard resolveTask == nil else {
            resolveAgain = true
            return
        }
        let resolver = PendingResolver(
            search: media.endpoint, library: library,
            isOpen: { [weak self] id in self?.isOpenInEditor(id) ?? false })
        let id = UUID()
        resolveTaskID = id
        resolveTask = Task { [weak self] in
            let report = await resolver.resolve(in: repository)
            guard let self, self.resolveTaskID == id else { return }
            self.resolveTask = nil
            self.resolveTaskID = nil
            guard self.repository === repository else { return }
            if report.saved > 0 { self.startSync(resolvesPending: false) }
            // The open editor's entry was left alone: run again once the editor closes (now, if it already has).
            if report.open > 0 {
                if self.openDraft == nil { self.resolveAgain = true } else { self.resolveAfterEditorCloses = true }
            }
            if self.resolveAgain {
                self.resolveAgain = false
                self.resolvePending()
            }
        }
    }

    // MARK: Editor

    /// Makes the editor's draft (`entry` nil: a new entry, with the picks of Today's photos in `start` and the default
    /// template's body) and registers it as the open editor. Nil while the journal is locked.
    func openEditor(entry: Entry?, start: TodaySelection? = nil, now: Date? = nil) -> EditorDraft? {
        guard let repository, lock.state == .unlocked else { return nil }
        let draft = EditorDraft(
            repository: repository, entry: entry, now: now ?? currentDate(), day: start?.day,
            media: start?.media ?? [],
            places: start?.places ?? [],
            body: entry == nil ? templates?.defaultTemplate?.body : nil)
        editorOpened(draft)
        return draft
    }

    /// The journal day of the open editor, while the journal is open; nil otherwise. The bedtime reminder shows no
    /// banner for that day (`NotificationRouter.presentation`).
    var openEditorDay: String? {
        guard repository != nil, lock.state == .unlocked else { return nil }
        return openDraft?.journalDay
    }

    /// Registers `draft` as the open editor. One editor is open at a time. The Done line of an earlier Done goes, and its
    /// question still running is cancelled: its answer never shows, also after this editor closes (its entry may be the
    /// one that opens).
    func editorOpened(_ draft: any OpenEditorDraft) {
        openDraft = draft
        moodDoneTask?.cancel()
        moodDoneTask = nil
        moodDoneLine = nil
    }

    /// The app leaves the foreground: the open editor's draft is saved as a normal local edit, with background time
    /// from iOS so a suspension does not stop the write halfway. A voice panel's stop that still waits for its last
    /// phrase goes first, so the save has it. A blank draft is not saved.
    @discardableResult
    func saveOpenDraft() -> Task<Void, Never>? {
        let panel = voicePanel?.isFinishing == true ? voicePanel : nil
        guard let draft = openDraft, draft.hasChangesToKeep || panel != nil, repository != nil else { return nil }
        let hold = BackgroundHold(backgroundTime, name: "OpenJournal: save the open entry") {}
        let task = Task {
            await panel?.waitForStop()
            if draft.hasChangesToKeep { try? await draft.save() }
            hold.end()
        }
        draftSaveTask = task
        return task
    }

    /// The editor's sheet was dismissed (not a viewer or sheet over it). Its "Your day" card is cleared: a load that
    /// still runs stores nothing. A pending-link run that left its entry alone runs again now.
    func editorClosed(_ draft: any OpenEditorDraft) {
        guard openDraft === draft else { return }
        openDraft = nil
        // One editor is open at a time, and it makes its card when it shows: the last card made is this editor's.
        yourDay?.clear()
        yourDay = nil
        // Its voice panel too.
        voicePanel?.close()
        voicePanel = nil
        if resolveAfterEditorCloses {
            resolveAfterEditorCloses = false
            resolvePending()
        }
    }

    /// True while the editor has the entry with `id` open (or writes to it).
    func isOpenInEditor(_ id: UUID) -> Bool {
        openDraft?.editingIDs.contains(id) ?? false
    }

    /// The entry to open in the editor after an unlock, once (see `lockNow()`).
    func takeResumeEntryID() -> UUID? {
        defer { resumeEntryID = nil }
        return resumeEntryID
    }

    /// What the editor uses: the library, Immich through the media layer, places, the location, Today's photos, the
    /// "Your day" card, the mood check-in's write to Apple Health (nil while "Save moods to Apple Health" is off), the
    /// templates for the Template menu, the voice panel (nil without a transcriber: no microphone button), and the mood
    /// model for the mood sheet's suggestion and the Done line (nil without one).
    func editorServices() -> EditorServices {
        var services = EditorServices(
            library: library, immichSearch: media?.endpoint, immichLookup: media?.endpoint, placeNames: placeNames,
            placeSearch: placeSearch, location: location,
            makeTodayPhotos: { [unowned self] day in self.makeTodayPhotosModel(day: day, purpose: .addToEntry) },
            makeYourDay: { [unowned self] day in self.makeYourDay(day: day) },
            saveMood: makeSaveMood(), templates: templates,
            makeVoicePanel: transcriber == nil ? nil : { [unowned self] insert in self.makeVoicePanel(insert: insert) })
        if let moodInferrer {
            services.moodInferrer = moodInferrer
            services.offerMood = { [weak self] draft in self?.offerMood(after: draft) }
            services.moodOffered = { [weak self] id in self?.markMoodOffered(id) }
            services.stressLevel = { [weak self] day in self?.cardStressLevel(forDay: day) }
        }
        return services
    }

    // MARK: Voice

    /// The editor's voice panel on the app's one transcriber; `insert` puts each finished phrase into the entry. Nil
    /// while the journal is locked and without a transcriber. Making it asks nothing: the permissions are asked at its
    /// first start. The lock stops the last one made.
    func makeVoicePanel(insert: @escaping @MainActor (String) -> Void) -> VoicePanelModel? {
        guard let transcriber, repository != nil, lock.state == .unlocked else { return nil }
        // One editor is open at a time: a panel from before stops.
        voicePanel?.close()
        let panel = VoicePanelModel(
            transcriber: transcriber, insert: insert, permissions: voicePermissions, languages: voiceLanguages,
            notificationCenter: notificationCenter)
        voicePanel = panel
        return panel
    }

    // MARK: Mood suggestions

    /// The "Suggest moods" run on the open journal; nil without a mood model. Its saves never go to Apple Health; a sync
    /// sends them to the server (sealed, as any edit).
    private func makeMoodSuggestions(_ repository: JournalRepository) -> MoodSuggestionRun? {
        guard let moodInferrer else { return nil }
        return MoodSuggestionRun(
            repository: repository, inferrer: moodInferrer,
            isOpenInEditor: { [weak self] id in self?.isOpenInEditor(id) ?? false },
            hasDefaultTitle: Self.hasDefaultTitle, keepAwake: keepAwake, saved: { [weak self] in self?.startSync() })
    }

    /// The lock (also the iPhone's, before it waits for the draft's save): the run stops and its review list goes (also
    /// for a page that still holds it), and the Done line's question stops and its line goes.
    private func stopMoodSuggestions() {
        moodSuggestions?.clear()
        moodDoneTask?.cancel()
        moodDoneTask = nil
        moodDoneLine = nil
    }

    /// The entry's title is its day's default title: the model does not read it.
    private static func hasDefaultTitle(_ entry: Entry) -> Bool {
        EntryDay.isDefaultTitle(entry.title, of: entry.day)
    }

    // MARK: The Done line

    /// Done saved `draft` (`EditorServices.finish`). For an entry this editor changed (`savedWhileOpen`: an entry
    /// opened and closed with Done and no edit is not offered) with no mood and enough text, not a conflict copy, while
    /// Apple Intelligence can run, the model reads the entry as Done saved it, in the background: Done never waits for
    /// it. When the editor's card has a stress level for the entry's day (`cardStressLevel`), the model reads it after
    /// the text, as one context line (`MoodSuggestionText.withStressContext`). Each entry is asked at most once per
    /// unlock (`offeredMoodEntries`). Only the last Done's question runs: a new one, an editor that opens and the lock
    /// cancel it. The answer shows as the Done line only when its question was not
    /// cancelled and the entry is still as Done saved it; an error shows nothing. Nothing about it is logged or stored.
    func offerMood(after draft: EditorDraft) {
        guard let repository, lock.state == .unlocked, let moodInferrer, draft.savedWhileOpen,
            let entry = draft.savedEntry, entry.conflictOf == nil, !offeredMoodEntries.contains(entry.id),
            !entry.extras.contains(where: { $0.kind == "mood" }),
            let entryText = MoodSuggestionText.text(of: entry, hasDefaultTitle: Self.hasDefaultTitle),
            moodInferrer.availability() == .available
        else { return }
        let text = MoodSuggestionText.withStressContext(entryText, level: cardStressLevel(forDay: entry.day))
        offeredMoodEntries.insert(entry.id)
        moodDoneTask?.cancel()
        moodDoneTask = Task { [weak self, weak draft] in
            // The error itself is dropped: it can hold the entry's text.
            let suggestion = try? await moodInferrer.suggest(for: text)
            guard let self, let suggestion, !Task.isCancelled, self.repository === repository, !repository.isClosed
            else { return }
            // Another editor is open now (the one that did Done may still be closing).
            if let open = self.openDraft, open !== draft { return }
            guard repository.entries.first(where: { $0.id == entry.id }) == entry else { return }
            self.showDoneLine(MoodDoneOffer(shown: entry, suggestion: suggestion))
        }
    }

    /// The mood sheet showed the model's mood for the entry `id`: it counts as offered, so Done shows no line for it
    /// (also after a Cancel in the sheet). In memory only; the lock clears it.
    func markMoodOffered(_ id: UUID) {
        guard repository != nil, lock.state == .unlocked else { return }
        offeredMoodEntries.insert(id)
    }

    /// The line shows for `moodDoneLineTime` (`moodDoneLineVoiceOverTime` while VoiceOver runs), unless it is tapped,
    /// dismissed or replaced first. The wait holds only the line's id, never the entry.
    private func showDoneLine(_ offer: MoodDoneOffer) {
        moodDoneLine = offer
        let time = isVoiceOverRunning() ? moodDoneLineVoiceOverTime : moodDoneLineTime
        let id = offer.id
        Task { [weak self] in
            try? await Task.sleep(for: time)
            guard let self, self.moodDoneLine?.id == id else { return }
            self.moodDoneLine = nil
        }
    }

    /// The Done line's "Add": the suggestion is saved over the entry as Done saved it, with the mood extra and nothing
    /// else (`JournalRepository.replace`). An entry changed since (here or on another device), deleted, unreadable or
    /// open in the editor is skipped, and nothing is said. It never writes to Apple Health.
    func addDoneMood() async {
        guard let offer = moodDoneLine else { return }
        moodDoneLine = nil
        guard let repository, !isOpenInEditor(offer.shown.id),
            let updated = MoodBackfill.applying(offer.suggestion, to: offer.shown)
        else { return }
        do {
            try await repository.replace(offer.shown, with: updated)
        } catch {
            return
        }
        guard self.repository === repository else { return }
        startSync()
    }

    /// The Done line's "×": the line goes, and the entry stays as it is.
    func dismissDoneMood() {
        moodDoneLine = nil
    }

    // MARK: Mood check-in

    /// Health can keep moods on this iPhone: Settings shows "Save moods to Apple Health".
    var canSaveMoodsToHealth: Bool { moodWriter != nil }

    /// Settings › Your day › "Save moods to Apple Health" (off by default).
    private(set) var moodToHealth: Bool {
        get {
            access(keyPath: \.moodToHealth)
            return config.moodToHealth
        }
        set {
            withMutation(keyPath: \.moodToHealth) { config.moodToHealth = newValue }
        }
    }

    /// Settings' switch. On asks Health to allow writing State of Mind (`requestWrite`: the system sheet shows only the
    /// first time) and turns on only after Health allows it (never while it asks); it returns Health's answer. Off
    /// stops the writes; nil.
    @discardableResult
    func setMoodToHealth(_ on: Bool) async -> MoodWriteStatus? {
        guard on, let moodWriter else {
            moodToHealth = false
            return nil
        }
        let status = await moodWriter.requestWrite()
        moodToHealth = status == .allowed
        return status
    }

    /// Settings › Your day on appear: the switch is on, but Health no longer allows writing State of Mind (the user
    /// changed it in the Health app). The switch goes off; true, so Settings shows the note. Health is not asked.
    func turnOffMoodToHealthIfDenied() -> Bool {
        guard moodToHealth, let moodWriter, moodWriter.writeStatus() == .denied else { return false }
        moodToHealth = false
        return true
    }

    /// The editor's write of a check-in for journal day `day`, at `moodSampleDate`. Errors are ignored: the mood is in
    /// the entry anyway. Nil while the switch is off or without Health; the switch is read again when it writes, so
    /// turned off after the editor opened, nothing is written.
    private func makeSaveMood() -> ((MoodCheckIn, String) async -> Void)? {
        guard config.moodToHealth, let moodWriter else { return nil }
        return { [weak self] checkIn, day in
            guard let self, self.config.moodToHealth else { return }
            try? await moodWriter.save(checkIn, at: self.moodSampleDate(forDay: day))
        }
    }

    /// When a check-in for journal day `day` goes into Health: now for today's journal day (also after midnight, while
    /// the day before is still the journal day), else that day at 20:00 on this iPhone's clock (never later than now).
    func moodSampleDate(forDay day: String) -> Date {
        let now = currentDate()
        guard day != journalDay(), let noon = EntryDay.date(from: day) else { return now }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let evening = calendar.date(bySettingHour: 20, minute: 0, second: 0, of: noon) ?? noon
        return min(evening, now)
    }

    // MARK: Your day

    /// Settings › Journal › Your day. The card's "Show my day" and "Not now" set it too.
    var yourDayChoice: YourDayChoice {
        get {
            access(keyPath: \.yourDayChoice)
            return config.yourDay
        }
        set {
            withMutation(keyPath: \.yourDayChoice) { config.yourDay = newValue }
        }
    }

    /// The "Your day" card for an editor on journal day `day`. Nil while the journal is locked and when the card is
    /// off. Making it asks and reads nothing; the lock clears the last one made.
    func makeYourDay(day: String) -> YourDayModel? {
        guard repository != nil, lock.state == .unlocked, config.yourDay != .off else { return nil }
        let model = YourDayModel(
            day: day, today: journalDay(), config: config, health: health, calendar: calendarEvents,
            places: dayPlaces ?? PhotoDayPlaces(library: library, immich: media?.endpoint, placeNames: placeNames))
        yourDay = model
        return model
    }

    /// The stress level of the open editor's "Your day" card (the last card made: the editor's closing and the lock
    /// clear it) for journal day `day`; nil when there is no card, it shows another day, or it has no level. Only the
    /// live mood suggestion reads it (the mood sheet and the Done line), never "Suggest moods". Nothing logs it.
    func cardStressLevel(forDay day: String) -> StressLevel? {
        guard let yourDay, yourDay.day == day else { return nil }
        return yourDay.stressLevel
    }

    // MARK: Journal days

    /// Today's journal day on `currentDate` (before 5 a.m., the day before).
    func journalDay() -> String {
        EntryDay.journalDay(for: currentDate())
    }

    /// Opens journal day `day` (a calendar tap, a day to fill, a reminder tap, a widget link): a new entry when it is
    /// empty, its entry, or the list of its entries (`CalendarModel.route(for:entries:today:)`). The timeline shows
    /// `habitRoute` when no sheet is up. While the journal is locked the day waits and opens after the unlock. While
    /// the app is not active (a tap that brings it back from the background) the day waits too: nothing is routed or
    /// opened under the privacy cover before `.active` decides the lock (`scenePhase`). A string that is not a day, or
    /// an empty future day, opens nothing.
    func open(day: String) {
        guard let target = CalendarDay(day) else { return }
        let request = DayRequest(day: target.text, askedOn: journalDay())
        guard let repository, lock.state == .unlocked, sceneIsActive else {
            pendingDay = request
            return
        }
        pendingDay = nil
        habitRoute = CalendarModel.route(for: target.text, entries: repository.entries, today: request.askedOn)
        habitRouteDay = habitRoute == nil ? nil : request
    }

    /// A widget's link (`JournalLink.today`, `openjournal://today`): opens today's journal day like a reminder tap
    /// (`open(day:)`): its entry, or a new entry; after Face ID while the journal is locked. A link that comes while an
    /// editor is open is ignored: the user is already writing, and a route kept for later would open a second new entry
    /// after the save. Any other link opens nothing.
    func open(url: URL) {
        guard JournalLink.isToday(url), openDraft == nil else { return }
        open(day: journalDay())
    }

    /// Opens the waiting day (`pendingDay`) while the journal is open and the app is active. A waiting day opens only
    /// on the journal day it was asked on (a reminder tap from last night does not start an entry on yesterday the
    /// next morning).
    private func openWaitingDay() {
        guard let waiting = pendingDay, repository != nil, lock.state == .unlocked, sceneIsActive else { return }
        pendingDay = nil
        if waiting.askedOn == journalDay() { open(day: waiting.day) }
    }

    /// A journal day to open, and the journal day it was asked on.
    private struct DayRequest {
        let day: String
        let askedOn: String
    }

    // MARK: Reminders

    /// The entries changed (or the reminder settings did): while the journal is open, the day marker gets the journal
    /// days with an entry and the current streak, and the daily reminders are scheduled again. It runs after the
    /// unlock, after every change of `repository.entries` (a save, a delete, a move, a sync), and when `RemindersModel`
    /// changes a setting. The marker and the notifications get journal days and the streak only, never entry content.
    /// The widgets reload when the marker changed, and at each unlock (`unlocking`).
    func entriesChanged(unlocking: Bool = false) {
        guard let repository, lock.state == .unlocked else { return }
        let days = Set(repository.entries.map(\.day))
        let today = EntryDay.journalCalendarDay(for: currentDate())
        let streak = HabitStats(entries: repository.entries, today: today).currentStreak
        let changed = (try? marker.update(daysWithEntries: days, today: today.text, streak: streak)) ?? false
        if changed || unlocking { reloadWidgets() }
        let reminded = marker.read().lastNudgedDay.map { Set([$0]) } ?? []
        let settings = config.reminderSettings
        let now = currentDate()
        let center = notifications
        let previous = reminderTask
        reminderTask = Task {
            await previous?.value
            await ReminderPlan.reschedule(
                daysWithEntries: days, settings: settings, now: now, alreadyReminded: reminded, center: center)
        }
    }

    /// Calls `entriesChanged()` after each change of `repository.entries`, while `repository` is the open one.
    private func observeEntries(of repository: JournalRepository) {
        withObservationTracking {
            _ = repository.entries
        } onChange: { [weak self, weak repository] in
            Task { @MainActor in
                guard let self, let repository, self.repository === repository else { return }
                self.entriesChanged()
                self.observeEntries(of: repository)
            }
        }
    }

    /// The timeline showed `habitRoute`.
    func clearRoute() {
        habitRoute = nil
        habitRouteDay = nil
    }

    // MARK: Today's photos

    /// The Today's photos sheet for `day`, on this iPhone's library and Immich through the media layer (the selector's
    /// address, no URL cache). Without an Immich key it shows the iPhone's photos only.
    func makeTodayPhotosModel(day: String, purpose: TodayPhotosModel.Purpose) -> TodayPhotosModel {
        TodayPhotosModel(
            day: day, purpose: purpose, library: library, immich: media?.endpoint, placeNames: placeNames,
            now: currentDate())
    }

    // MARK: Week in review

    /// The week in review for today's journal day, on the app's one Health reader. Health is read only while the
    /// "Your day" card is on, and never asked.
    private func makeWeekReview(_ repository: JournalRepository) -> WeekReviewModel {
        WeekReviewModel(
            repository: repository, health: health, choiceOn: config.yourDay == .on, today: journalDay())
    }

    /// The calendar shows, or the timeline checks the journal day: while the journal is open, a week in review made for
    /// another journal day (05:00 passed) or another "Your day" choice is cleared and made again.
    func refreshWeekReview() {
        guard let repository, lock.state == .unlocked, let review = weekReview,
            review.today != journalDay() || review.choiceOn != (config.yourDay == .on)
        else { return }
        review.clear()
        weekReview = makeWeekReview(repository)
    }

    /// "Write the weekly review": the editor's draft of a new entry on the Sunday `day`, titled and filled from the
    /// week in review (`WeekReview.title`, `WeekReview.body` with the facts of the entries now), registered as the open
    /// editor. Health's lines come from the card's last read, only while the "Your day" card is still on. The title and
    /// the body alone are nothing to keep: nothing is saved until the user changes something and saves. Nil while the
    /// journal is locked, and for a day that is not a Sunday or is after today.
    func openReview(day: String) -> EditorDraft? {
        guard let repository, lock.state == .unlocked, let sunday = CalendarDay(day), WeekReview.isReviewDay(day),
            sunday <= EntryDay.journalCalendarDay(for: currentDate())
        else { return nil }
        let facts = WeekReview.facts(entries: repository.entries, endingOn: sunday.text)
        let health = weekReview.flatMap { $0.today == sunday.text && config.yourDay == .on ? $0 : nil }
        let draft = EditorDraft(
            repository: repository, entry: nil, now: currentDate(), day: sunday.text,
            body: WeekReview.body(facts, sleepAverage: health?.sleepAverage, healthWorkouts: health?.healthWorkouts),
            title: WeekReview.title(facts, locale: .current))
        editorOpened(draft)
        return draft
    }

    // MARK: Network

    /// Watches the network path (Wi-Fi joined or left, VPN up or down) for the life of the app. Each change drops the
    /// home choices at once; the sync waits until the path settles.
    func startNetworkMonitor() {
        guard networkMonitor == nil else { return }
        networkMonitor = NetworkMonitor(generation: network) { [weak self] in
            self?.networkSettled()
        }
    }

    /// The network changed: the home addresses must prove themselves again, and an open journal syncs on the
    /// address that fits the new network.
    func networkChanged() {
        network.advance()
        networkSettled()
    }

    /// After a network change: an open journal syncs (the next pick proves the home address again).
    func networkSettled() {
        guard repository != nil, lock.state == .unlocked else { return }
        startSync()
    }

    // MARK: Settings

    /// Settings › Lock after: immediately, 1, 5, 15 minutes, 1 hour.
    static let lockAfterChoices: [TimeInterval] = [0, 60, 300, 900, 3600]

    /// Stores the time the journal stays open in the background and applies it at once (at most an hour).
    func setLockAfter(_ seconds: TimeInterval) {
        let seconds = Self.clampedLockAfter(seconds)
        config.lockAfter = seconds
        lock.lockAfter = seconds
    }

    /// A new Immich key is stored (Settings › Change Immich key): the video players stop, and the media layer is made
    /// again on the stored key. An open journal's photo positions start again on it.
    func immichKeyChanged() {
        dropMedia()
        makeMediaIfNeeded()
        photoPositions?.clear()
        photoPositions = repository == nil ? nil : PhotoPositions(source: media?.endpoint)
    }

    /// The Change Immich key page, or nil without an Immich address. A key that works is stored, then
    /// `immichKeyChanged()` runs, then `onSaved`.
    func makeImmichKeyModel(onSaved: @escaping @MainActor () -> Void = {}) -> ImmichKeyModel? {
        guard let url = config.immichURL else { return nil }
        _ = try? selectorsIfNeeded()
        return ImmichKeyModel(
            immichURL: url, selector: immichSelector, vault: vault, makeImmich: immichProbe,
            onSaved: { [weak self] in
                self?.immichKeyChanged()
                onSaved()
            })
    }

    /// Immich on its selector with the stored key, for Settings' status check. Nil without an Immich address or key.
    func immichStatusEndpoint() -> FailoverEndpoint<any ImmichProbe>? {
        _ = try? selectorsIfNeeded()
        guard let selector = immichSelector, let key = (try? vault.secret(.immichAPIKey)) ?? nil, !key.isEmpty else {
            return nil
        }
        let makeProbe = immichProbe
        return FailoverEndpoint(selector: selector) { makeProbe($0, key) }
    }

    /// The model for the Addresses sheet, or nil before setup is done.
    func makeAddressesModel() -> AddressesModel? {
        guard let server = try? selectorsIfNeeded(), let token = try? vault.secret(.deviceToken), !token.isEmpty
        else { return nil }
        let proof = endpoints.makeServerProof(config.deviceId ?? "", token)
        let checks = AddressesModel.Checks(
            serverAway: HealthProbe.openJournal(), serverHome: proof, immich: endpoints.immichPing)
        // A sync after a save: the next pick proves the new address, and no stopped pull leaves "Offline" standing.
        return AddressesModel(
            config: config, server: server, immich: immichSelector, checks: checks,
            onSaved: { [weak self] in self?.networkSettled() })
    }

    /// Settings › Check recovery key, with the open journal's key (`KeyringKeeper.check`). Nil while it is locked,
    /// and when the journal locked during the check (`lockNow()` stops it).
    func checkRecoveryKey(_ text: String, again: String?) async -> KeyringKeeper.CheckResult? {
        guard let key = lock.key, lock.state == .unlocked else { return nil }
        let keyrings = self.keyrings
        let task = Task { await keyrings.check(recoveryText: text, again: again, journalKey: key) }
        recoveryCheck = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if recoveryCheck == task { recoveryCheck = nil }
        guard !task.isCancelled, lock.state == .unlocked else { return nil }
        return result
    }

    /// Settings' Markdown export, on `exportDirectory` and the app's clock. While Settings holds one, the same one.
    func makeExportModel() -> ExportModel {
        if let export { return export }
        let model = ExportModel(directory: exportDirectory, now: currentDate, pause: exportPause)
        export = model
        return model
    }

    // MARK: Pair again

    /// The Pair again sheet, on the server's away address with this iPhone's keyring copy. Nil before setup.
    func makeRepairModel() -> RepairModel? {
        guard let url = config.serverURL else { return nil }
        return RepairModel(
            serverURL: url, deviceName: UIDevice.current.name, cachedKeyring: config.cachedKeyring,
            makeServer: makeSetupServer, onPaired: { [weak self] in await self?.replacePairing($0) })
    }

    /// A new pairing replaces the old one (Pair again). An unlock that is opening the journal ends first; then the
    /// journal locks, and every sync and the pending-link run are stopped and waited for; then the new token and
    /// device id are stored, and the selectors, the sync engine and the media layer are dropped. The store stays: the
    /// next unlock makes the engine, the repository and its models again on it, and its first sync sends the entries
    /// that were not synced. No unlock runs before that (the lock screen's own unlock waits); then Face ID asks at
    /// once.
    func replacePairing(_ result: PairResult) async {
        isReplacingPairing = true
        // An unlock that is opening the journal on the old engine ends first, so its repository never shows after
        // the new pairing: it shows now, and the lock below closes it with the rest.
        while isOpening { await withCheckedContinuation { openWaiters.append($0) } }
        let running = Array(syncTasks.values) + [resolveTask].compactMap { $0 }
        lockNow()
        for task in running { await task.value }
        do {
            try vault.store(result.token, for: .deviceToken)
        } catch {
            isReplacingPairing = false
            errorMessage = SetupFlow.vaultMessage
            return
        }
        config.deviceId = result.deviceId
        serverSelector = nil
        immichSelector = nil
        engine = nil
        dropMedia()
        isReplacingPairing = false
        unlockRequest += 1
    }

    // MARK: Helpers

    /// Makes the selectors from the stored addresses and pairing. Returns the server's selector.
    private func selectorsIfNeeded() throws -> EndpointSelector {
        if let serverSelector { return serverSelector }
        guard let url = config.serverURL, let token = try vault.secret(.deviceToken), !token.isEmpty else {
            throw KeyVaultError.notFound
        }
        let server = endpoints.serverSelector(
            away: url, home: config.serverHomeURL, deviceId: config.deviceId, token: token, network: network)
        serverSelector = server
        if let immichURL = config.immichURL {
            immichSelector = endpoints.immichSelector(away: immichURL, home: config.immichHomeURL, server: server)
        }
        return server
    }

    /// The server's keyring calls on the server's selector, with the stored token. Throws before setup.
    private func keyringEndpoint() throws -> FailoverEndpoint<any KeyringServer> {
        let selector = try selectorsIfNeeded()
        guard let token = try vault.secret(.deviceToken), !token.isEmpty else { throw KeyVaultError.notFound }
        let makeKeyringServer = self.makeKeyringServer
        return FailoverEndpoint(selector: selector) { makeKeyringServer($0, token) }
    }

    /// Stops the video players and drops the media layer (a new Immich key, a new pairing).
    private func dropMedia() {
        videoPlayback.stopAll()
        media = nil
    }

    /// Makes the Immich media layer on Immich's selector. Without an Immich key the views show placeholders.
    private func makeMediaIfNeeded() {
        guard media == nil, let selector = immichSelector,
            let key = (try? vault.secret(.immichAPIKey)) ?? nil, !key.isEmpty
        else { return }
        media = ImmichMedia(
            selector: selector, apiKey: key, store: thumbnails, session: mediaSession ?? ImmichMedia.makeSession())
        // Made before the journal opens (at unlock): closed until it is open.
        if repository == nil { media?.close() }
    }

    private func makeEngineIfNeeded() throws -> SyncEngine {
        if let engine { return engine }
        guard let token = (try vault.secret(.deviceToken)), !token.isEmpty else { throw KeyVaultError.notFound }
        let selector = try selectorsIfNeeded()
        // One store for the folder: a new engine (after Pair again) works on the store that is open.
        let store: LocalStore
        if let open = self.store {
            store = open
        } else {
            try FileManager.default.createDirectory(at: storeDirectory, withIntermediateDirectories: true)
            store = try LocalStore(directory: storeDirectory)
        }
        let makeAPI = self.makeAPI
        let api = FailoverJournalAPI(selector: selector) { makeAPI($0, token) }
        let engine = SyncEngine(api: api, store: store)
        self.store = store
        self.engine = engine
        return engine
    }
}

/// The app model, once it exists, for closures made in its `init` (the keyring keeper's server).
@MainActor private final class Owner {
    weak var model: AppModel?
}

/// A main-queue block observer that is removed when this object goes away.
private final class NotificationObservation {
    private let center: NotificationCenter
    private let token: NSObjectProtocol

    init(center: NotificationCenter, name: Notification.Name, action: @escaping @MainActor @Sendable () -> Void) {
        self.center = center
        token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        }
    }

    deinit { center.removeObserver(token) }
}
