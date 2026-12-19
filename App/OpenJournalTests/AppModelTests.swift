import Foundation
import Security
import SwiftUI
import Synchronization
import Testing
import UIKit
import UserNotifications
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
        /// The settings' own UserDefaults suite.
        let defaults: UserDefaults
        /// The models' notifications and day marker: fakes, never the iPhone's notification center or marker folder.
        let notifications = FakeNotifications()
        let marker = HabitMarker.temporary()

        init(setUp: Bool = true) throws {
            defaults = UserDefaults(suiteName: "AppModelTests-\(UUID().uuidString)")!
            config = AppConfig(defaults: defaults)
            if setUp {
                config.serverURL = URL(string: "https://journal.example.test")
                config.immichURL = URL(string: "https://immich.example.test")
                try vault.storeJournalKey(.generate())
                try vault.store("token", for: .deviceToken)
                try vault.store("immich", for: .immichAPIKey)
            }
        }

        /// Each model gets its own notification center unless one is given, so a test that posts never
        /// reaches another test's model.
        /// The "Your day" sources, the mood writer and the mood model are nil unless a test gives fakes: never the
        /// iPhone's Health, calendars or Apple Intelligence.
        @MainActor func model(
            directory: URL? = nil, notificationCenter: NotificationCenter = NotificationCenter(),
            backgroundTime: (any BackgroundTime)? = nil, mediaSession: URLSession? = nil,
            currentDate: @escaping () -> Date = Date.init, health: (any HealthReading)? = nil,
            calendarEvents: (any CalendarReading)? = nil, dayPlaces: (any DayPlaceFinding)? = nil,
            moodWriter: (any MoodHealthWriting)? = nil, transcriber: (any VoiceTranscribing)? = nil,
            moodInferrer: (any MoodInferring)? = nil
        ) -> AppModel {
            let api = api
            let clock = clock
            return AppModel(
                vault: vault, config: config, storeDirectory: directory ?? self.directory,
                makeAPI: { _, _ in api }, makeKeyringServer: { _, _ in api }, backgroundTime: backgroundTime,
                mediaSession: mediaSession, now: { clock.instant },
                biometryLockedOut: { false }, currentDate: currentDate, notificationCenter: notificationCenter,
                notifications: notifications, marker: marker, health: health, calendarEvents: calendarEvents,
                dayPlaces: dayPlaces, moodWriter: moodWriter, transcriber: transcriber,
                voiceLanguages: .fixed([Locale(identifier: "en_US")]), voicePermissions: { true },
                moodInferrer: moodInferrer)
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
            makeAPI: { _, _ in OfflineAPI() }, notifications: FakeNotifications(), marker: .temporary(),
            moodInferrer: nil)
        await model.unlock()
        await model.syncTask?.value
        #expect(model.lastSyncError != nil)
        #expect(model.syncNote == .offline)
        #expect(model.repository != nil)
    }

    @Test func unauthorizedSyncShowsPairingMessage() async throws {
        let rig = try Rig()
        // The server does not know this iPhone's token (revoked, or restored from an older snapshot).
        let model = AppModel(
            vault: rig.vault, config: rig.config, storeDirectory: rig.directory,
            makeAPI: { _, _ in UnauthorizedAPI() }, notificationCenter: NotificationCenter(),
            notifications: FakeNotifications(), marker: .temporary(), moodInferrer: nil)
        await model.unlock()
        _ = try await #require(model.repository).save(draft("kept"), original: nil)
        await model.refresh()
        #expect(model.syncNote == .unpaired)
        #expect(
            model.syncNote?.text
                == "This iPhone is no longer paired with the server. Your entries are safe on this iPhone.")
        // The entries stay open on this iPhone.
        #expect(model.repository?.entries.map(\.body) == ["kept"])
        // Transport errors keep the short note.
        #expect(AppModel.SyncNote.offline.text == "Offline")
    }

    @Test func deviceLockLocksJournal() async throws {
        let rig = try Rig()
        let center = NotificationCenter()
        let model = rig.model(notificationCenter: center)
        await model.unlock()
        await model.syncTask?.value
        weak let weakRepository = model.repository
        #expect(weakRepository != nil)
        #expect(model.screen == .journal)

        // The iPhone locks: the app goes to the background, then protected data becomes unavailable, well before
        // the lockAfter time.
        model.scenePhase(.background)
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        #expect(model.lock.state == .locked)
        #expect(model.lock.key == nil)
        #expect(model.repository == nil)
        #expect(weakRepository == nil)
        #expect(model.screen == .locked)

        // Back after a few seconds: still locked, and Face ID is asked again.
        let request = model.unlockRequest
        rig.clock.advance(5)
        model.scenePhase(.active)
        #expect(model.screen == .locked)
        #expect(model.unlockRequest == request + 1)
        await model.unlock()
        #expect(model.screen == .journal)
    }

    /// Background time that the test ends early (`expireAll()`), as iOS can.
    @MainActor private final class FakeBackgroundTime: BackgroundTime {
        private var next = 1
        private var handlers: [Int: @MainActor () -> Void] = [:]
        private(set) var names: [String] = []
        private(set) var ended = 0

        /// Holds not ended yet.
        var held: Int { handlers.count }

        func begin(_ name: String, expired: @escaping @MainActor () -> Void) -> BackgroundTimeToken {
            names.append(name)
            defer { next += 1 }
            handlers[next] = expired
            return BackgroundTimeToken(rawValue: next)
        }

        func end(_ token: BackgroundTimeToken) {
            if handlers.removeValue(forKey: token.rawValue) != nil { ended += 1 }
        }

        func expireAll() {
            for handler in handlers.values { handler() }
        }
    }

    /// An editor draft whose save never ends until the gate opens.
    @MainActor private final class StuckDraft: OpenEditorDraft {
        let entryID = UUID()
        var editingIDs: Set<UUID> { [entryID] }
        let journalDay = "2026-12-17"
        var hasChangesToKeep = true
        let gate = TestGate()
        private(set) var saves = 0

        func save() async throws {
            saves += 1
            await gate.wait()
        }
    }

    @Test func deviceLockSavesOpenDraft() async throws {
        let rig = try Rig()
        let center = NotificationCenter()
        let time = FakeBackgroundTime()
        let model = rig.model(notificationCenter: center, backgroundTime: time)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)

        // A new entry in the editor: a title, text, a photo still on this iPhone and a place. Nothing is saved yet.
        let draft = try #require(model.openEditor(entry: nil))
        #expect(model.openDraft === draft)
        draft.title = "Night walk"
        draft.text = "Typed just before the lock.\nSecond line."
        let photo = PendingPhoto(
            localIdentifier: "LOCK/L0/001", sha1Base64: ImmichFixtures.checksum(5), capturedAt: LibraryPhotosTests.noon,
            pixelWidth: 4032, pixelHeight: 3024)
        draft.media = [MediaRef(link: .pending(photo), type: .photo)]
        let place = Place(name: "Square", latitude: -23.5573, longitude: -46.6834, source: .current)
        draft.places = [place]
        #expect(repository.entries.isEmpty)

        // The iPhone locks: the lock waits for the draft's save, with background time from iOS, then locks and gives
        // the time back.
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        let pending = try #require(model.pendingLock)
        #expect(time.held == 1)
        await pending.value
        #expect(time.held == 0)
        #expect(time.ended == 1)
        #expect(model.lock.state == .locked)
        #expect(model.lock.key == nil)
        #expect(model.repository == nil)
        #expect(model.screen == .locked)

        // After the unlock the whole draft is there, and the editor opens it again.
        await model.unlock()
        let entries = try #require(model.repository).entries
        #expect(entries.count == 1)
        let saved = try #require(entries.first)
        #expect(saved.id == draft.entryID)
        #expect(saved.title == "Night walk")
        #expect(saved.body == "Typed just before the lock.\nSecond line.")
        #expect(saved.media == draft.media)
        #expect(saved.places == [place])
        #expect(model.takeResumeEntryID() == saved.id)
        #expect(model.takeResumeEntryID() == nil)
        // The old editor is gone with the lock.
        #expect(model.openDraft == nil)

        // Nothing unsaved: the lock is at once.
        let reopened = EditorDraft(repository: try #require(model.repository), entry: saved)
        model.editorOpened(reopened)
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        #expect(model.pendingLock == nil)
        #expect(model.lock.state == .locked)
    }

    @Test func deviceLockWaitsForTheDraftOnlyBriefly() async throws {
        let rig = try Rig()
        let center = NotificationCenter()
        let model = rig.model(notificationCenter: center)
        model.draftSaveTimeout = .milliseconds(100)
        await model.unlock()
        await model.syncTask?.value

        // A save that does not end: the lock still comes after the timeout.
        let stuck = StuckDraft()
        model.editorOpened(stuck)
        let started = ContinuousClock.now
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        #expect(model.lock.state == .unlocked)
        // A second notice does not start a second wait.
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        await model.pendingLock?.value
        #expect(stuck.saves == 1)
        #expect(model.lock.state == .locked)
        #expect(model.repository == nil)
        #expect(started.duration(to: .now) < .seconds(2))
        stuck.gate.open()

        // A lock that comes another way during the wait wins, and the old wait never locks the next unlock.
        await model.unlock()
        let second = StuckDraft()
        model.editorOpened(second)
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        let waiting = try #require(model.pendingLock)
        model.lockNow()
        #expect(model.pendingLock == nil)
        await model.unlock()
        await waiting.value
        #expect(model.lock.state == .unlocked)
        #expect(model.screen == .journal)
        second.gate.open()
    }

    @Test func deviceLockLocksWhenTheBackgroundTimeEnds() async throws {
        let rig = try Rig()
        let center = NotificationCenter()
        let time = FakeBackgroundTime()
        let model = rig.model(notificationCenter: center, backgroundTime: time)
        // A long wait: only iOS ending the background time can stop it.
        model.draftSaveTimeout = .seconds(60)
        await model.unlock()
        await model.syncTask?.value

        let stuck = StuckDraft()
        model.editorOpened(stuck)
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        #expect(time.held == 1)
        #expect(model.lock.state == .unlocked)

        // iOS ends the time: the journal locks at once, the key and the entries go, and the hold ends.
        time.expireAll()
        #expect(model.lock.state == .locked)
        #expect(model.lock.key == nil)
        #expect(model.repository == nil)
        #expect(model.screen == .locked)
        #expect(model.pendingLock == nil)
        #expect(time.held == 0)

        // The old wait never locks the next unlock.
        await model.unlock()
        stuck.gate.open()
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.lock.state == .unlocked)
        #expect(model.screen == .journal)
    }

    @Test func leavingTheForegroundSavesTheOpenEditorWithBackgroundTime() async throws {
        let rig = try Rig()
        let time = FakeBackgroundTime()
        let model = rig.model(backgroundTime: time)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)

        // No editor, or a blank new entry: nothing to save, no background time.
        model.scenePhase(.inactive)
        #expect(model.draftSaveTask == nil)
        let blank = try #require(model.openEditor(entry: nil))
        model.scenePhase(.inactive)
        #expect(model.draftSaveTask == nil)
        #expect(time.names.isEmpty)

        // Typed text: saved as a local edit while the app holds background time.
        blank.text = "Written before the app switcher."
        model.scenePhase(.inactive)
        let save = try #require(model.draftSaveTask)
        #expect(time.held == 1)
        await save.value
        #expect(time.held == 0)
        #expect(repository.entries.map(\.body) == ["Written before the app switcher."])
        model.scenePhase(.active)

        // An open entry emptied to be rewritten is not saved empty by itself.
        model.editorClosed(blank)
        let saved = try #require(repository.entries.first)
        let edit = try #require(model.openEditor(entry: saved))
        edit.text = ""
        let before = model.draftSaveTask
        model.scenePhase(.background)
        #expect(model.draftSaveTask == before)
        #expect(repository.entries.first?.body == "Written before the app switcher.")
    }

    /// The bedtime reminder: no banner while the editor is open on its day (that day is being written), a banner in
    /// every other case, and always for "Test now".
    @Test func reminderBannerHidesWhileItsDayIsInTheEditor() async throws {
        let rig = try Rig()
        let model = rig.model()
        await model.unlock()
        let repository = try #require(model.repository)
        let entry = try await repository.save(draft("Evening"), original: nil)
        #expect(model.openEditorDay == nil)
        let editor = try #require(model.openEditor(entry: entry))
        #expect(model.openEditorDay == "2026-12-17")
        model.editorClosed(editor)
        #expect(model.openEditorDay == nil)

        // The request as the notification center gives it: its id and the day in its userInfo.
        let content = UNMutableNotificationContent()
        content.userInfo = [NotificationRouter.dayKey: "2026-12-17"]
        let request = UNNotificationRequest(
            identifier: ReminderPlan.id(for: "2026-12-17"), content: content, trigger: nil)
        #expect(NotificationRouter.presentation(for: request, editorDay: "2026-12-17") == [.list])
        #expect(NotificationRouter.presentation(for: request, editorDay: nil) == [.banner, .list])

        let daily = ReminderPlan.id(for: "2026-12-17")
        #expect(NotificationRouter.presentation(id: daily, day: "2026-12-17", editorDay: nil) == [.banner, .list])
        #expect(NotificationRouter.presentation(id: daily, day: "2026-12-17", editorDay: "2026-12-17") == [.list])
        #expect(
            NotificationRouter.presentation(id: daily, day: "2026-12-17", editorDay: "2026-12-16") == [.banner, .list])
        #expect(
            NotificationRouter.presentation(id: BedtimeCheck.testID, day: "2026-12-17", editorDay: "2026-12-17")
                == [.banner, .list])
    }

    @Test func openEditorIsRegisteredUntilItsSheetCloses() async throws {
        let rig = try Rig()
        let center = NotificationCenter()
        let model = rig.model(notificationCenter: center, backgroundTime: FakeBackgroundTime())
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let entry = try await repository.save(draft("Viewer test"), original: nil)

        // The editor registers when the app makes its draft. Only the sheet's dismissal (`editorClosed`) or the lock
        // ends that; a viewer or a sheet over the editor calls neither.
        let first = try #require(model.openEditor(entry: entry))
        #expect(model.isOpenInEditor(entry.id))
        // A late dismissal of an older editor does not close the open one.
        let older = EditorDraft(repository: repository, entry: entry)
        model.editorClosed(older)
        #expect(model.openDraft === first)
        // An editor that went away without a dismissal is not held (weak).
        do {
            let gone = EditorDraft(repository: repository, entry: entry)
            model.editorOpened(gone)
        }
        #expect(model.openDraft == nil)
        #expect(!model.isOpenInEditor(entry.id))

        // Open again; the text changes while the viewer is up; the iPhone locks: N1 saves the edit.
        let editor = try #require(model.openEditor(entry: entry))
        editor.text = "Typed, then the viewer opened."
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        await model.pendingLock?.value
        #expect(model.lock.state == .locked)
        await model.unlock()
        #expect(model.repository?.entries.map(\.body) == ["Typed, then the viewer opened."])
        #expect(model.takeResumeEntryID() == entry.id)
        // The editor of before the lock closes late: nothing changes.
        model.editorClosed(editor)
        #expect(model.openDraft == nil)
        // A journal that is locked opens no editor.
        model.lockNow()
        #expect(model.openEditor(entry: nil) == nil)
    }

    @Test func secondLockKeepsTheEntryToResume() async throws {
        let rig = try Rig()
        let center = NotificationCenter()
        let model = rig.model(notificationCenter: center, backgroundTime: FakeBackgroundTime())
        await model.unlock()
        await model.syncTask?.value
        let entry = try await #require(model.repository).save(draft("Resume me"), original: nil)
        // The editor's sheet holds the draft; the app's reference is weak.
        let editor = try #require(model.openEditor(entry: entry))
        #expect(model.openDraft === editor)

        // The journal locks with the editor open, then a second lock comes (the device lock after the background
        // lock): the editor's entry still opens after the unlock.
        model.lockNow()
        model.lockNow()
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        #expect(model.lock.state == .locked)
        await model.unlock()
        #expect(model.takeResumeEntryID() == entry.id)
        #expect(model.takeResumeEntryID() == nil)
        withExtendedLifetime(editor) {}
    }

    @Test func editorSheetNeverClosesANewerEditor() async throws {
        let rig = try Rig()
        let model = rig.model(backgroundTime: FakeBackgroundTime())
        await model.unlock()
        await model.syncTask?.value
        let entry = try await #require(model.repository).save(draft("Two editors"), original: nil)
        var sheet = EditorSheet()

        sheet.open(entry, model: model)
        let first = try #require(sheet.target?.draft)
        #expect(sheet.isPresented && sheet.target?.isNew == false)
        #expect(model.openDraft === first)
        // Done: the sheet slides away, but its onDismiss has not run yet. No editor opens in that time.
        sheet.isPresented = false
        #expect(!sheet.canOpen)
        sheet.open(nil, model: model)
        #expect(sheet.target?.draft === first)
        #expect(model.openDraft === first)

        // The onDismiss runs with the draft it captured: that draft is unregistered, then an editor may open.
        sheet.dismissed(first, model: model)
        #expect(sheet.target == nil && sheet.canOpen)
        #expect(model.openDraft == nil)
        sheet.open(nil, model: model)
        let second = try #require(sheet.target?.draft)
        #expect(second !== first && sheet.target?.isNew == true)
        #expect(model.openDraft === second)

        // A late dismissal of the first editor leaves the second open and registered.
        sheet.dismissed(first, model: model)
        #expect(sheet.target?.draft === second)
        #expect(model.openDraft === second)
        #expect(model.isOpenInEditor(second.entryID))
    }

    @Test func resolverWaitsForTheEditorToClose() async throws {
        var rig = try Rig()
        let sha1 = ImmichFixtures.checksum(8)
        let assetId = UUID().uuidString.lowercased()
        let asset = ImmichFixtures.json(id: assetId, checksum: sha1, takenAt: LibraryPhotosTests.noon)
        let found = try JSONSerialization.data(withJSONObject: ["assets": ["items": [asset], "nextCursor": NSNull()]])
        let host = StubURLProtocol.add { request in
            guard request.httpMethod == "POST", request.url?.path == "/api/search/metadata" else {
                return StubReply(status: 404)
            }
            return StubReply(status: 200, body: found)
        }
        rig.config.immichURL = URL(string: "https://\(host)")
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let api = rig.api
        let model = AppModel(
            vault: rig.vault, config: rig.config, storeDirectory: rig.directory, makeAPI: { _, _ in api },
            makeKeyringServer: { _, _ in api }, library: LibraryPhotos(
                library: FakePhotoLibrary(access: .denied), cacheFile: folder.url.appendingPathComponent("c.json")),
            mediaSession: StubURLProtocol.session(), now: { rig.clock.instant }, notificationCenter: NotificationCenter(),
            notifications: FakeNotifications(), marker: .temporary(), moodInferrer: nil)
        await model.unlock()
        await model.syncTask?.value
        await model.resolveTask?.value
        let repository = try #require(model.repository)
        let photo = PendingPhoto(
            localIdentifier: "EDIT/L0/001", sha1Base64: sha1, capturedAt: LibraryPhotosTests.noon, pixelWidth: 4032,
            pixelHeight: 3024)
        var entry = draft("Lunch")
        entry.media = [MediaRef(link: .pending(photo), type: .photo)]
        entry = try await repository.save(entry, original: nil)

        // The entry is open in the editor: a run leaves it alone.
        let editor = try #require(model.openEditor(entry: entry))
        #expect(model.isOpenInEditor(entry.id))
        model.resolvePending()
        await model.resolveTask?.value
        #expect(repository.entries == [entry])
        #expect(StubURLProtocol.requests(host).isEmpty)

        // The editor saves an edit: no copy.
        editor.text = "Lunch with Ana"
        #expect(await editor.finish() == .saved)
        #expect(repository.entries.count == 1)

        // The editor closes: a run links the photo, on top of the edit.
        model.editorClosed(editor)
        #expect(!model.isOpenInEditor(entry.id))
        let run = try #require(model.resolveTask)
        await run.value
        #expect(repository.entries.count == 1)
        #expect(repository.entries.first?.body == "Lunch with Ana")
        #expect(repository.entries.first?.media == [MediaRef(link: .immich(assetId: assetId), type: .photo)])
        #expect(repository.entries.first?.conflictOf == nil)
    }

    @Test func placeNamesClearedOnLockAndTodayOpensOnTheDay() async throws {
        let rig = try Rig()
        let center = NotificationCenter()
        let naming = FakePlaceNaming([(GeoPoint(latitude: 10, longitude: 10), "Somewhere")])
        let names = PlaceNames(naming: naming)
        let api = rig.api
        let model = AppModel(
            vault: rig.vault, config: rig.config, storeDirectory: rig.directory, makeAPI: { _, _ in api },
            makeKeyringServer: { _, _ in api }, placeNames: names, now: { rig.clock.instant },
            notificationCenter: center,
            notifications: FakeNotifications(), marker: .temporary(), moodInferrer: nil)
        await model.unlock()
        #expect(model.placeNames === names)
        let today = model.makeTodayPhotosModel(day: "2026-12-16", purpose: .addToEntry)
        #expect(today.day == "2026-12-16")
        #expect(today.purpose == .addToEntry)
        #expect(today.library === model.library)

        // A looked-up point stays in memory only until the lock.
        _ = await names.lookUp(GeoPoint(latitude: 10, longitude: 10))
        #expect(names.cached(GeoPoint(latitude: 10, longitude: 10)) != nil)
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        #expect(model.screen == .locked)
        #expect(names.cached(GeoPoint(latitude: 10, longitude: 10)) == nil)
    }

    @Test func memoryCacheClearedOnLock() async throws {
        let rig = try Rig()
        let center = NotificationCenter()
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let thumbnails = ThumbnailStore(directory: folder.url)
        let api = rig.api
        let model = AppModel(
            vault: rig.vault, config: rig.config, storeDirectory: rig.directory, makeAPI: { _, _ in api },
            makeKeyringServer: { _, _ in api }, thumbnails: thumbnails, now: { rig.clock.instant },
            notificationCenter: center,
            notifications: FakeNotifications(), marker: .temporary(), moodInferrer: nil)
        await model.unlock()
        await model.syncTask?.value
        // The media layer sits on the same store, on Immich's selector.
        let media = try #require(model.media)
        #expect(media.store === thumbnails)
        #expect(media.endpoint.selector === model.immichSelector)

        let id = UUID().uuidString.lowercased()
        let key = ThumbnailKey(assetId: id, size: .thumbnail)
        _ = await thumbnails.store(TestPictures.png(), for: key, generation: thumbnails.generation)
        #expect(media.cachedImage(id: id, size: .thumbnail) != nil)

        // The iPhone locks: the decoded pictures go with the key.
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        #expect(model.screen == .locked)
        #expect(thumbnails.memoryCount == 0)
        #expect(media.cachedImage(id: id, size: .thumbnail) == nil)
        // The protected file stays for the next unlock.
        #expect(folder.files == [key.fileName])

        // The lock after time in the background empties it too.
        await model.unlock()
        _ = await thumbnails.store(TestPictures.png(), for: key, generation: thumbnails.generation)
        #expect(thumbnails.memoryCount == 1)
        model.scenePhase(.background)
        rig.clock.advance(120)
        model.scenePhase(.active)
        #expect(model.screen == .locked)
        #expect(thumbnails.memoryCount == 0)

        // A memory warning empties it while unlocked.
        await model.unlock()
        _ = await thumbnails.store(TestPictures.png(), for: key, generation: thumbnails.generation)
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(thumbnails.memoryCount == 0)
        #expect(model.screen == .journal)
    }

    @Test func lockStopsVideoPlayers() async throws {
        let rig = try Rig()
        let center = NotificationCenter()
        let model = rig.model(notificationCenter: center)
        await model.unlock()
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
        #expect(model.videoPlayback.count == 1)

        // The iPhone locks: the player stops and drops its item, so no request with the key goes out after it.
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        #expect(model.screen == .locked)
        #expect(player.currentItem == nil)
        #expect(video.state == .loading)
    }

    /// The lock closes the media layer (no request with the Immich key starts after it, also from a picture that tries
    /// again or a video that rebuilds), and the unlock opens it.
    @Test func lockClosesMedia() async throws {
        let rig = try Rig()
        let model = rig.model()
        await model.unlock()
        let media = try #require(model.media)
        #expect(media.isOpen)
        model.lockNow()
        #expect(!media.isOpen)
        await model.unlock()
        #expect(model.media === media)
        #expect(media.isOpen)
    }

    /// Photo positions live while the journal is open: the lock empties the store, also for a page that still holds
    /// it, and drops it.
    @Test func lockDropsPhotoPositions() async throws {
        let rig = try Rig()
        // The demo Immich answers for the rig's Immich address.
        let model = rig.model(mediaSession: DemoImmich.session())
        #expect(model.photoPositions == nil)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        var entry = draft("Snow")
        entry.media = [MediaRef(link: .immich(assetId: "6f1c2a50-0008-4a8e-9c1d-000000000008"), type: .photo)]
        _ = try await repository.save(entry, original: nil)
        let positions = try #require(model.photoPositions)
        await positions.load(repository.entries)
        #expect(positions.positions.count == 1)
        #expect(positions.state == .finished)

        model.lockNow()
        #expect(model.photoPositions == nil)
        #expect(positions.positions.isEmpty)
        #expect(positions.state == .idle)
    }

    /// Stats live while the journal is open, with the calendar's habit start: the lock empties the model, also for a
    /// page that still holds it, and drops it.
    @Test func lockDropsStats() async throws {
        let rig = try Rig()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)) ?? Date()
        let model = rig.model(currentDate: { now })
        #expect(model.stats == nil)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let saved = try await repository.save(draft("Snow"), original: nil)
        model.calendar?.habitStart = "2026-12-01"
        let stats = try #require(model.stats)
        await stats.refresh()
        guard case .ready(let counted) = stats.state else {
            Issue.record("expected stats, got \(stats.state)")
            return
        }
        #expect(counted.content.entryCount == 1)
        #expect(counted.consistency.start == CalendarDay("2026-12-01"))
        #expect(counted.today == CalendarDay("2026-12-18"))
        #expect(stats.entry(saved.id)?.body == "Snow")

        model.lockNow()
        #expect(model.stats == nil)
        #expect(stats.state == .idle)
        #expect(stats.entry(saved.id) == nil)
        await stats.refresh()
        #expect(stats.state == .idle)
    }

    /// The templates are read from `templates.oj` in the store folder at unlock; the lock empties the model, also for a
    /// Settings page that still holds it, and drops it. The next unlock reads the file again.
    @Test func lockDropsTemplates() async throws {
        let rig = try Rig()
        let model = rig.model()
        #expect(model.templates == nil)
        await model.unlock()
        let templates = try #require(model.templates)
        #expect(templates.templates == JournalTemplate.builtIns)
        let evening = JournalTemplate(id: UUID(), name: "Evening", body: "**Wins**\n- ")
        try await templates.save(evening)
        #expect(FileManager.default.fileExists(atPath: rig.directory.appendingPathComponent("templates.oj").path))

        model.lockNow()
        #expect(model.templates == nil)
        #expect(templates.templates.isEmpty)
        // The page that still holds the model reads and writes nothing more.
        await templates.load()
        #expect(templates.templates.isEmpty)
        await #expect(throws: TemplatesError.locked) { try await templates.save(evening) }

        await model.unlock()
        let next = try #require(model.templates)
        #expect(next !== templates)
        #expect(next.templates == JournalTemplate.builtIns + [evening])
    }

    /// A new entry starts with the default template's body (Topics, one empty bullet, unless Settings chose another);
    /// the title stays the day's default, and the starting body alone is nothing to keep. An opened entry keeps its own
    /// text. An unknown default is Topics.
    @Test func defaultTemplateStartsNewEntry() async throws {
        let rig = try Rig()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)) ?? Date()
        let model = rig.model(currentDate: { now })
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let templates = try #require(model.templates)
        #expect(model.editorServices().templates === templates)

        let topics = try #require(model.openEditor(entry: nil))
        #expect(topics.text == "- ")
        #expect(topics.canApplyTemplate)
        model.editorClosed(topics)

        let evening = JournalTemplate(id: UUID(), name: "Evening", body: "**Wins**\n- ")
        try await templates.save(evening)
        templates.defaultID = evening.id
        let draft = try #require(model.openEditor(entry: nil))
        #expect(draft.text == "**Wins**\n- ")
        #expect(EntryDay.isDefaultTitle(draft.title, of: "2026-12-18"))
        #expect(draft.canApplyTemplate)
        #expect(!draft.canFinish)
        #expect(!draft.hasChangesToKeep)
        #expect(draft.cancel() == .close)
        // With Today's photos' picks too.
        let start = TodaySelection(day: "2026-12-17", media: [], places: [])
        let picked = try #require(model.openEditor(entry: nil, start: start))
        #expect(picked.text == "**Wins**\n- ")
        model.editorClosed(picked)

        // An opened entry keeps its own text, and offers no template.
        let saved = try await repository.save(self.draft("Snow"), original: nil)
        let edit = try #require(model.openEditor(entry: saved))
        #expect(edit.text == "Snow")
        #expect(!edit.canApplyTemplate)
        model.editorClosed(edit)

        // A default that is not a template (deleted, or from another journal's file): Topics.
        try await templates.delete(evening.id)
        #expect(try #require(model.openEditor(entry: nil)).text == "- ")
        templates.defaultID = UUID()
        #expect(try #require(model.openEditor(entry: nil)).text == "- ")
        // Topics deleted too: still one empty bullet, as before templates.
        try await templates.delete(JournalTemplate.topicsID)
        #expect(try #require(model.openEditor(entry: nil)).text == "- ")
    }

    /// The "Your day" card lives while the journal is open: the lock clears the last card made, also for an editor
    /// that still holds it, and no card is made while the journal is locked.
    @Test func lockClearsYourDay() async throws {
        var rig = try Rig()
        rig.config.yourDay = .on
        let model = rig.model(health: DemoHealth(), calendarEvents: DemoCalendar(), dayPlaces: DemoDayPlaces())
        #expect(model.makeYourDay(day: "2026-12-19") == nil)
        await model.unlock()
        await model.syncTask?.value
        let card = try #require(model.makeYourDay(day: model.journalDay()))
        await card.load()
        #expect(card.phase == .ready)
        #expect(!card.items.isEmpty && !card.places.isEmpty && !card.prompts.isEmpty)

        model.lockNow()
        #expect(card.phase == .cleared)
        #expect(card.items.isEmpty && card.places.isEmpty && card.prompts.isEmpty && card.notes.isEmpty)
        #expect(model.makeYourDay(day: "2026-12-19") == nil)
    }

    /// The editor's sheet closes: its card is cleared at once (a load that still runs stores nothing), not only at the
    /// lock. A late dismissal of another editor leaves the open editor's card alone.
    @Test func editorCloseClearsItsYourDay() async throws {
        var rig = try Rig()
        rig.config.yourDay = .on
        let model = rig.model(health: DemoHealth(), calendarEvents: DemoCalendar(), dayPlaces: DemoDayPlaces())
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let editor = try #require(model.openEditor(entry: nil))
        let card = try #require(model.makeYourDay(day: model.journalDay()))
        await card.load()
        #expect(card.phase == .ready)
        #expect(!card.items.isEmpty)

        model.editorClosed(EditorDraft(repository: repository, entry: nil))
        #expect(card.phase == .ready)
        #expect(!card.items.isEmpty)

        model.editorClosed(editor)
        #expect(card.phase == .cleared)
        #expect(card.items.isEmpty && card.places.isEmpty && card.prompts.isEmpty && card.notes.isEmpty)

        // The next editor's card: its load runs when the sheet closes, and ends with nothing stored.
        let next = try #require(model.openEditor(entry: nil))
        let running = try #require(model.makeYourDay(day: model.journalDay()))
        let load = Task { await running.load() }
        await Task.yield()
        model.editorClosed(next)
        await load.value
        #expect(running.phase == .cleared)
        #expect(running.items.isEmpty && running.places.isEmpty && running.prompts.isEmpty)
    }

    // MARK: Voice

    /// The lock while the voice panel listens (Review Focus 1): the panel shows it stopped at once, the transcriber's
    /// stop (the microphone off first) is asked for without a wait, and nothing more goes into the entry: not the
    /// phrase that the transcriber still finishes at its stop, not a phrase after it. No panel while locked.
    @Test func lockStopsListening() async throws {
        let rig = try Rig()
        let transcriber = ScriptedTranscriber(lastEvents: [.phrase("Finished at the stop")])
        let model = rig.model(transcriber: transcriber)
        #expect(model.makeVoicePanel { _ in } == nil)
        await model.unlock()
        await model.syncTask?.value
        let entry = VoicePanelModelTests.Entry()
        let panel = try #require(model.makeVoicePanel { entry.phrases.append($0) })
        await panel.start(locale: Locale(identifier: "en_US"))
        transcriber.send(.phrase("Went to the gym"))
        #expect(await eventually { entry.phrases == ["Went to the gym"] })
        transcriber.send(.volatile("Lunch with"))
        #expect(await eventually { panel.volatileText == "Lunch with" })

        model.lockNow()
        #expect(panel.state == .idle)
        #expect(panel.volatileText.isEmpty)
        // A cancel, not a stop: nothing is finalized.
        #expect(await eventually { transcriber.cancels == 1 })
        #expect(transcriber.stops == 0)
        transcriber.send(.phrase("Sent after the lock"))
        try await Task.sleep(for: .milliseconds(50))
        #expect(entry.phrases == ["Went to the gym"])
        #expect(model.makeVoicePanel { _ in } == nil)
        // A view that still holds the closed panel cannot start it again.
        #expect(panel.isClosed)
        await panel.toggle()
        #expect(panel.state == .idle)
        #expect(transcriber.starts.count == 1)
    }

    /// The iPhone locks while the panel listens and the editor has text to save: the panel stops at once, before the
    /// save that the lock waits for, so nothing more goes into the entry while it saves.
    @Test func deviceLockStopsListeningBeforeTheSave() async throws {
        let rig = try Rig()
        let transcriber = ScriptedTranscriber(lastEvents: [.phrase("Finished at the stop")])
        let model = rig.model(backgroundTime: FakeBackgroundTime(), transcriber: transcriber)
        await model.unlock()
        await model.syncTask?.value
        let draft = try #require(model.openEditor(entry: nil))
        draft.text = "- Gym"
        let entry = VoicePanelModelTests.Entry()
        let panel = try #require(model.makeVoicePanel { entry.phrases.append($0) })
        await panel.start(locale: Locale(identifier: "en_US"))

        model.deviceWillLock()
        #expect(model.pendingLock != nil)
        #expect(panel.state == .idle)
        #expect(await eventually { transcriber.cancels == 1 })
        #expect(transcriber.stops == 0)
        await model.pendingLock?.value
        #expect(model.screen == .locked)
        #expect(entry.phrases.isEmpty)
    }

    /// The editor's sheet closes: its panel stops, and nothing more goes in. Without a transcriber there is no
    /// microphone button (no panel maker).
    @Test func editorCloseStopsListening() async throws {
        let rig = try Rig()
        let transcriber = ScriptedTranscriber(lastEvents: [.phrase("Finished at the stop")])
        let model = rig.model(transcriber: transcriber)
        await model.unlock()
        await model.syncTask?.value
        let draft = try #require(model.openEditor(entry: nil))
        let entry = VoicePanelModelTests.Entry()
        let made = model.editorServices().makeVoicePanel?({ entry.phrases.append($0) })
        let panel = try #require(made)
        await panel.start(locale: Locale(identifier: "en_US"))

        model.editorClosed(draft)
        #expect(panel.state == .idle)
        #expect(await eventually { transcriber.cancels == 1 })
        #expect(transcriber.stops == 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(entry.phrases.isEmpty)

        let silent = try Rig().model()
        await silent.unlock()
        #expect(silent.editorServices().makeVoicePanel == nil)
        #expect(silent.makeVoicePanel { _ in } == nil)
    }

    /// The app leaves the foreground: listening stops (the microphone is never on in the background). As with Stop,
    /// the phrase that the transcriber still finishes goes in, and the background save waits for it, so the saved
    /// entry has it.
    @Test func leavingTheForegroundStopsListening() async throws {
        let rig = try Rig()
        let transcriber = ScriptedTranscriber(lastEvents: [.phrase("Lunch with Ana")], holdsStop: true)
        let model = rig.model(backgroundTime: FakeBackgroundTime(), transcriber: transcriber)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let draft = try #require(model.openEditor(entry: nil))
        draft.text = "- Gym"
        let panel = try #require(model.makeVoicePanel { draft.text += "\n- " + $0 })
        await panel.start(locale: Locale(identifier: "en_US"))

        model.scenePhase(.inactive)
        await model.draftSaveTask?.value
        #expect(panel.state == .listening)
        model.scenePhase(.background)
        #expect(panel.state == .idle)
        #expect(await eventually { transcriber.isStopHeld })
        try await Task.sleep(for: .milliseconds(30))
        #expect(repository.entries.first?.body == "- Gym")
        transcriber.releaseStop()
        await model.draftSaveTask?.value
        #expect(transcriber.stops == 1)
        #expect(repository.entries.count == 1)
        #expect(repository.entries.first?.body == "- Gym\n- Lunch with Ana")
    }

    /// Stop, then Done while the stop still waits for the transcriber, then a second Done: Done is not allowed while
    /// the panel finishes; the save waits for the last phrase; the second Done is ignored (one save, one "saved").
    @Test func doneWaitsForTheLastDictatedPhrase() async throws {
        let rig = try Rig()
        let transcriber = ScriptedTranscriber(lastEvents: [.phrase("Lunch with Ana")], holdsStop: true)
        let model = rig.model(transcriber: transcriber)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let draft = try #require(model.openEditor(entry: nil))
        draft.text = "- Gym"
        let panel = try #require(model.makeVoicePanel { draft.text += "\n- " + $0 })
        await panel.start(locale: Locale(identifier: "en_US"))
        let services = model.editorServices()

        let stopping = Task { await panel.stop() }
        #expect(await eventually { transcriber.isStopHeld })
        #expect(panel.isFinishing)
        let first = Task { await services.finish(draft, voice: panel) }
        #expect(await eventually { !draft.canFinish })
        let second = Task { await services.finish(draft, voice: panel) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(repository.entries.isEmpty)

        transcriber.releaseStop()
        let results = [await first.value, await second.value]
        await stopping.value
        #expect(results.filter { $0 == .saved }.count == 1)
        #expect(results.filter { $0 == .ignored }.count == 1)
        #expect(repository.entries.count == 1)
        #expect(repository.entries.first?.body == "- Gym\n- Lunch with Ana")
        #expect(transcriber.stops == 1)
    }

    /// Cancel stops listening at once, before "Discard changes?" shows. As with Stop, the phrase that the transcriber
    /// still finishes goes in (Keep editing keeps it); the transcriber is stopped, never cancelled. A panel that does not
    /// listen, and no panel, change nothing.
    @Test func cancelStopsListening() async throws {
        let rig = try Rig()
        let transcriber = ScriptedTranscriber(lastEvents: [.phrase("Lunch with Ana")], holdsStop: true)
        let model = rig.model(transcriber: transcriber)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let draft = try #require(model.openEditor(entry: nil))
        draft.text = "- Gym"
        let panel = try #require(model.makeVoicePanel { draft.text += "\n- " + $0 })
        await panel.start(locale: Locale(identifier: "en_US"))
        let services = model.editorServices()

        #expect(services.cancel(draft, voice: panel) == .askToDiscard)
        #expect(panel.state == .idle)
        #expect(!panel.isListening)
        #expect(await eventually { transcriber.isStopHeld })
        transcriber.releaseStop()
        await panel.waitForStop()
        #expect(draft.text == "- Gym\n- Lunch with Ana")
        #expect(transcriber.stops == 1)
        #expect(transcriber.cancels == 0)

        // Stopped already: a second Cancel stops nothing more.
        #expect(services.cancel(draft, voice: panel) == .askToDiscard)
        #expect(transcriber.stops == 1)
        let blank = EditorDraft(repository: repository, entry: nil)
        #expect(services.cancel(blank, voice: nil) == .close)
    }

    /// Settings' switch: off makes no card.
    @Test func offChoiceMakesNoCard() async throws {
        let rig = try Rig()
        let model = rig.model()
        await model.unlock()
        await model.syncTask?.value
        #expect(model.yourDayChoice == .notAsked)
        #expect(model.makeYourDay(day: model.journalDay())?.phase == .intro)

        model.yourDayChoice = .off
        #expect(rig.config.yourDay == .off)
        #expect(model.makeYourDay(day: model.journalDay()) == nil)
        model.yourDayChoice = .on
        #expect(model.makeYourDay(day: model.journalDay())?.phase == .loading)
    }

    // MARK: Mood check-in

    /// A fake Apple Health writer: it answers `status` and records each save in memory. `whileAsking` reads the app's
    /// state inside each request, before the answer (`seenWhileAsking`).
    private final class FakeMoodWriter: MoodHealthWriting {
        private struct State {
            var status: MoodWriteStatus
            var requests = 0
            var saves: [(checkIn: MoodCheckIn, date: Date)] = []
            var seenWhileAsking: [Bool] = []
        }

        private let state: Mutex<State>
        private let whileAsking: (@Sendable () -> Bool)?

        init(status: MoodWriteStatus = .allowed, whileAsking: (@Sendable () -> Bool)? = nil) {
            state = Mutex(State(status: status))
            self.whileAsking = whileAsking
        }

        var requests: Int { state.withLock { $0.requests } }
        var saves: [(checkIn: MoodCheckIn, date: Date)] { state.withLock { $0.saves } }
        var seenWhileAsking: [Bool] { state.withLock { $0.seenWhileAsking } }

        /// Health changes its answer (the user changed it in the Health app).
        func set(_ status: MoodWriteStatus) { state.withLock { $0.status = status } }

        func writeStatus() -> MoodWriteStatus { state.withLock { $0.status } }

        func requestWrite() async -> MoodWriteStatus {
            let seen = whileAsking?()
            return state.withLock {
                if let seen { $0.seenWhileAsking.append(seen) }
                $0.requests += 1
                return $0.status
            }
        }

        func save(_ checkIn: MoodCheckIn, at date: Date) async throws {
            state.withLock { $0.saves.append((checkIn, date)) }
        }
    }

    /// `hour:minute` on `day` of December 2026 on this iPhone's clock.
    private static func december(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private static let calm = MoodCheckIn(valence: .slightlyPleasant, labels: [.calm], associations: [.work])
    private static let happy = MoodCheckIn(valence: .pleasant, labels: [.happy], associations: [.friends])

    /// The switch is on: a mood edited twice in one editor is written once, at Done, with the last check-in and the
    /// time now (today). A second Done writes nothing more, and no mood word goes to UserDefaults.
    @Test func doneWritesOnceWithSwitch() async throws {
        var rig = try Rig()
        rig.config.moodToHealth = true
        let writer = FakeMoodWriter()
        let clock = WallClock(Self.december(19, 22, 30))
        let model = rig.model(currentDate: { clock.now }, moodWriter: writer)
        await model.unlock()
        await model.syncTask?.value
        let draft = try #require(model.openEditor(entry: nil))
        let services = model.editorServices()
        #expect(services.saveMood != nil)

        draft.setMood(Self.calm)
        draft.setMood(Self.happy)
        #expect(writer.saves.isEmpty)
        #expect(await services.finish(draft) == .saved)
        #expect(writer.saves.count == 1)
        #expect(writer.saves.first?.checkIn == Self.happy)
        #expect(writer.saves.first?.date == clock.now)
        #expect(try #require(model.repository).entries.first?.extras == [Extra(kind: "mood", text: "Happy · Friends")])

        #expect(await services.finish(draft) == .saved)
        #expect(writer.saves.count == 1)
        let stored = rig.defaults.dictionaryRepresentation().values.map { "\($0)" }
        #expect(!stored.contains { $0.contains("Happy") || $0.contains("Friends") })
    }

    /// The switch is on: the app's save when it leaves the foreground, the lock's save and Discard never write.
    @Test func cancelNeverWrites() async throws {
        var rig = try Rig()
        rig.config.moodToHealth = true
        let writer = FakeMoodWriter()
        let model = rig.model(moodWriter: writer)
        await model.unlock()
        await model.syncTask?.value
        let draft = try #require(model.openEditor(entry: nil))
        let services = model.editorServices()
        #expect(services.saveMood != nil)

        draft.setMood(Self.happy)
        await model.saveOpenDraft()?.value
        #expect(draft.savedWhileOpen)
        #expect(await services.discard(draft) == .discarded)
        #expect(writer.saves.isEmpty)
        #expect(try #require(model.repository).entries.isEmpty)

        // The iPhone locks with a mood in the open editor: the lock saves the entry and writes nothing.
        let next = try #require(model.openEditor(entry: nil))
        next.setMood(Self.happy)
        model.deviceWillLock()
        await model.pendingLock?.value
        #expect(model.lock.state == .locked)
        #expect(writer.saves.isEmpty)
    }

    /// The switch is off (the default): no writer for the editor, and Done writes nothing.
    @Test func switchOffNeverWrites() async throws {
        let rig = try Rig()
        #expect(!rig.config.moodToHealth)
        let writer = FakeMoodWriter()
        let model = rig.model(moodWriter: writer)
        await model.unlock()
        await model.syncTask?.value
        let draft = try #require(model.openEditor(entry: nil))
        let services = model.editorServices()
        #expect(services.saveMood == nil)

        draft.setMood(Self.happy)
        #expect(await services.finish(draft) == .saved)
        #expect(writer.saves.isEmpty)
        #expect(writer.requests == 0)
    }

    /// Today's journal day writes now; another day writes at its 20:00 on this iPhone's clock; at 00:40 the journal day
    /// is still yesterday, and it writes now.
    @Test func sampleDateRules() async throws {
        var rig = try Rig()
        rig.config.moodToHealth = true
        let writer = FakeMoodWriter()
        let clock = WallClock(Self.december(19, 22, 30))
        let model = rig.model(currentDate: { clock.now }, moodWriter: writer)
        let saveMood = try #require(model.editorServices().saveMood)

        await saveMood(Self.happy, "2026-12-19")
        await saveMood(Self.happy, "2026-12-16")
        clock.now = Self.december(20, 0, 40)
        #expect(model.journalDay() == "2026-12-19")
        await saveMood(Self.happy, "2026-12-19")
        #expect(
            writer.saves.map(\.date) == [Self.december(19, 22, 30), Self.december(16, 20), Self.december(20, 0, 40)])
        #expect(writer.saves.allSatisfy { $0.checkIn == Self.happy })
    }

    /// Settings' "Save moods to Apple Health": on asks Health; it stays on only when Health allows writing.
    @Test func moodSwitchFollowsHealth() async throws {
        let rig = try Rig()
        let denied = FakeMoodWriter(status: .denied)
        let model = rig.model(moodWriter: denied)
        #expect(model.canSaveMoodsToHealth)
        #expect(!model.moodToHealth)
        #expect(await model.setMoodToHealth(true) == .denied)
        #expect(denied.requests == 1)
        #expect(!model.moodToHealth)
        #expect(!rig.config.moodToHealth)

        let allowed = FakeMoodWriter(status: .allowed)
        let other = rig.model(moodWriter: allowed)
        #expect(await other.setMoodToHealth(true) == .allowed)
        #expect(other.moodToHealth)
        #expect(rig.config.moodToHealth)
        #expect(await other.setMoodToHealth(false) == nil)
        #expect(!other.moodToHealth)
        #expect(allowed.requests == 1)

        // No Health on this iPhone: no switch.
        #expect(!rig.model().canSaveMoodsToHealth)
    }

    /// Health says no: the stored flag never turns on, not even while Health asks. Health says yes: the flag turns on
    /// only after the answer.
    @Test func deniedLeavesTheStoredFlagOff() async throws {
        let rig = try Rig()
        // UserDefaults is thread-safe; the fake reads it inside the request.
        nonisolated(unsafe) let defaults = rig.defaults
        let denied = FakeMoodWriter(status: .denied) { defaults.bool(forKey: "oj.moodToHealth") }
        let model = rig.model(moodWriter: denied)
        #expect(await model.setMoodToHealth(true) == .denied)
        #expect(denied.seenWhileAsking == [false])
        #expect(!model.moodToHealth)
        #expect(!rig.config.moodToHealth)
        #expect(defaults.object(forKey: "oj.moodToHealth") as? Bool != true)

        let allowed = FakeMoodWriter(status: .allowed) { defaults.bool(forKey: "oj.moodToHealth") }
        let other = rig.model(moodWriter: allowed)
        #expect(await other.setMoodToHealth(true) == .allowed)
        #expect(allowed.seenWhileAsking == [false])
        #expect(other.moodToHealth)
        #expect(rig.config.moodToHealth)
    }

    /// Settings › Your day on appear: the switch is on but Health no longer allows writing (changed in the Health app),
    /// so the switch goes off and Settings shows the note. Allowed, or the switch off: nothing changes. Health is not
    /// asked again.
    @Test func settingsTurnsTheSwitchOffWhenHealthDenies() async throws {
        let rig = try Rig()
        let writer = FakeMoodWriter(status: .allowed)
        let model = rig.model(moodWriter: writer)
        #expect(!model.turnOffMoodToHealthIfDenied())
        #expect(await model.setMoodToHealth(true) == .allowed)
        #expect(!model.turnOffMoodToHealthIfDenied())
        #expect(model.moodToHealth)

        writer.set(.denied)
        #expect(model.turnOffMoodToHealthIfDenied())
        #expect(!model.moodToHealth)
        #expect(!rig.config.moodToHealth)
        #expect(!model.turnOffMoodToHealthIfDenied())
        #expect(writer.requests == 1)

        // The switch off and Health denied: nothing to turn off, no note.
        let off = rig.model(moodWriter: FakeMoodWriter(status: .denied))
        #expect(!off.turnOffMoodToHealthIfDenied())
        // No Health on this iPhone: nothing.
        #expect(!rig.model().turnOffMoodToHealthIfDenied())
    }

    /// The editor's write reads the switch when it writes: turned off after the editor opened, Done writes nothing.
    @Test func switchTurnedOffAfterOpenNeverWrites() async throws {
        var rig = try Rig()
        rig.config.moodToHealth = true
        let writer = FakeMoodWriter()
        let model = rig.model(moodWriter: writer)
        await model.unlock()
        await model.syncTask?.value
        let draft = try #require(model.openEditor(entry: nil))
        let services = model.editorServices()
        #expect(services.saveMood != nil)

        draft.setMood(Self.happy)
        #expect(await model.setMoodToHealth(false) == nil)
        #expect(await services.finish(draft) == .saved)
        #expect(writer.saves.isEmpty)
    }

    /// A new Immich key: the store read with the old key is emptied, and a new one reads with the new key.
    @Test func newImmichKeyReplacesPhotoPositions() async throws {
        let rig = try Rig()
        let model = rig.model(mediaSession: DemoImmich.session())
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        var entry = draft("Snow")
        entry.media = [MediaRef(link: .immich(assetId: "6f1c2a50-0008-4a8e-9c1d-000000000008"), type: .photo)]
        _ = try await repository.save(entry, original: nil)
        let old = try #require(model.photoPositions)
        await old.load(repository.entries)
        #expect(old.positions.count == 1)

        model.immichKeyChanged()
        let new = try #require(model.photoPositions)
        #expect(new !== old)
        #expect(old.positions.isEmpty)
        #expect(new.positions.isEmpty)
        await new.load(repository.entries)
        #expect(new.positions.count == 1)

        // While locked, a new key makes no store.
        model.lockNow()
        model.immichKeyChanged()
        #expect(model.photoPositions == nil)
    }

    @Test func pendingPhotoResolvedAfterSync() async throws {
        var rig = try Rig()
        let sha1 = ImmichFixtures.checksum(7)
        let assetId = UUID().uuidString.lowercased()
        let asset = ImmichFixtures.json(id: assetId, checksum: sha1, takenAt: LibraryPhotosTests.noon)
        let found = try JSONSerialization.data(withJSONObject: ["assets": ["items": [asset], "nextCursor": NSNull()]])
        let none = try JSONSerialization.data(withJSONObject: ["assets": ["items": [], "nextCursor": NSNull()]])
        // Immich's metadata search, by checksum.
        let host = StubURLProtocol.add { request in
            guard request.httpMethod == "POST", request.url?.path == "/api/search/metadata" else {
                return StubReply(status: 404)
            }
            let body = (try? JSONSerialization.jsonObject(with: StubURLProtocol.body(of: request))) as? [String: Any]
            let filter = body?["filter"] as? [String: Any]
            let wanted = (filter?["checksum"] as? [String: Any])?["in"] as? [String] ?? []
            return StubReply(status: 200, body: wanted.contains(sha1) ? found : none)
        }
        rig.config.immichURL = URL(string: "https://\(host)")
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let api = rig.api
        let model = AppModel(
            vault: rig.vault, config: rig.config, storeDirectory: rig.directory, makeAPI: { _, _ in api },
            makeKeyringServer: { _, _ in api }, library: LibraryPhotos(
                library: FakePhotoLibrary(access: .denied), cacheFile: folder.url.appendingPathComponent("c.json")),
            mediaSession: StubURLProtocol.session(), now: { rig.clock.instant }, notificationCenter: NotificationCenter(),
            notifications: FakeNotifications(), marker: .temporary(), moodInferrer: nil)
        await model.unlock()
        await model.syncTask?.value
        await model.resolveTask?.value
        // Nothing pending: Immich is not asked.
        #expect(StubURLProtocol.requests(host).isEmpty)

        // A photo still on the iPhone is added; Done syncs.
        let repository = try #require(model.repository)
        let photo = PendingPhoto(
            localIdentifier: "NEW/L0/001", sha1Base64: sha1, capturedAt: LibraryPhotosTests.noon, pixelWidth: 4032,
            pixelHeight: 3024)
        var entry = draft("Lunch")
        entry.media = [MediaRef(link: .pending(photo), type: .photo, caption: "Ana")]
        let saved = try await repository.save(entry, original: nil)
        model.startSync()
        await model.syncTask?.value
        // The run after the sync links it, and a sync pushes the change.
        await model.resolveTask?.value
        await model.syncTask?.value
        #expect(repository.entries.map(\.id) == [saved.id])
        #expect(repository.entries.first?.media == [MediaRef(link: .immich(assetId: assetId), type: .photo, caption: "Ana")])
        #expect(repository.unsyncedIDs.isEmpty)
        #expect(model.resolveTask == nil)
        // Through the media layer: Immich's address from its selector, the key in a header.
        let requests = StubURLProtocol.requests(host)
        #expect(requests.count == 1)
        #expect(requests.first?.value(forHTTPHeaderField: "x-api-key") == "immich")

        // The lock stops a run and drops it.
        model.resolvePending()
        model.lockNow()
        #expect(model.resolveTask == nil)
    }

    @Test func restoreRouteWithLocalEntriesNeverCreatesJournal() async throws {
        let rig = try Rig()
        // Paired and Immich set, but no journal key (Face ID changed): the restore step.
        let keyless = MemoryVault()
        try keyless.store("token", for: .deviceToken)
        try keyless.store("immich", for: .immichAPIKey)
        func routed() throws -> SetupFlow {
            let model = AppModel(
                vault: keyless, config: rig.config, storeDirectory: rig.directory,
                makeAPI: { _, _ in OfflineAPI() }, notificationCenter: NotificationCenter(),
                notifications: FakeNotifications(), marker: .temporary(), moodInferrer: nil)
            #expect(model.screen == .setup)
            return try #require(model.setupFlow)
        }
        // While this iPhone holds nothing, a new journal is allowed.
        let empty = try routed()
        #expect(empty.step == .restore)
        #expect(empty.allowsNewJournal)

        // This iPhone holds an entry (written while it still had the key).
        let model = rig.model()
        await model.unlock()
        _ = try await #require(model.repository).save(draft("kept"), original: nil)
        model.lockNow()

        let flow = try routed()
        #expect(flow.step == .restore)
        #expect(!flow.allowsNewJournal)
        flow.startNewJournalInstead()
        #expect(flow.step == .restore)
        // Pairing again from the start never offers a new journal over these entries either.
        try keyless.store("", for: .deviceToken)
        let again = try routed()
        #expect(again.step == .server)
        #expect(!again.allowsNewJournal)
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

    @Test func lockDuringSyncDropsKey() async throws {
        let rig = try Rig()
        let gate = GateAPI()
        let model = AppModel(
            vault: rig.vault, config: rig.config, storeDirectory: rig.directory,
            makeAPI: { _, _ in gate }, now: { rig.clock.instant },
            notifications: FakeNotifications(), marker: .temporary(), moodInferrer: nil)
        await model.unlock()
        // Only a weak reference to the repository is kept here.
        weak let weakRepository = model.repository
        #expect(weakRepository != nil)
        let first = try #require(model.syncTask)
        // Wait until the first sync is inside the API call.
        for _ in 0..<500 where await gate.calls == 0 { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await gate.calls == 1)
        // A save and a pull to refresh queue more syncs behind the first one.
        _ = try await model.repository?.save(draft("secret"), original: nil)
        let second = model.startSync()
        let third = Task { await model.refresh() }
        try await Task.sleep(for: .milliseconds(50))

        model.lockNow()
        #expect(model.repository == nil)

        await gate.release()
        await first.value
        await second.value
        await third.value
        // No task kept the repository (and so the key), and no sync reached the API after the lock.
        #expect(weakRepository == nil)
        #expect(await gate.calls == 1)
    }

    @Test func recoveryFlowNeverOffersNewJournal() async throws {
        let rig = try Rig()
        let model = rig.model()
        model.beginRecovery()
        let flow = try #require(model.recoveryFlow)
        #expect(flow.step == .restore)
        // No Face ID prompt while the recovery cover is open.
        await model.unlock()
        #expect(rig.vault.readsStarted == 0)
        model.cancelRecovery()
        #expect(model.recoveryFlow == nil)
    }

    @Test func draftSavedWhenAppGoesInactive() async throws {
        let rig = try Rig()
        let model = rig.model()
        await model.unlock()
        let repository = try #require(model.repository)
        let editor = EditorDraft(repository: repository, entry: nil)

        // Blank text saves nothing.
        await editor.appPhaseChanged(.inactive)
        #expect(repository.entries.isEmpty)

        editor.title = "Walk"
        editor.text = "first"
        await editor.appPhaseChanged(.inactive)
        #expect(repository.entries.map(\.body) == ["first"])
        let id = try #require(repository.entries.first?.id)

        // A second pause updates the same entry: the id is stable.
        editor.text = "second"
        await editor.appPhaseChanged(.background)
        #expect(repository.entries.count == 1)
        #expect(repository.entries.first?.id == id)
        #expect(repository.entries.first?.body == "second")

        // Active does not save.
        editor.text = "third"
        await editor.appPhaseChanged(.active)
        #expect(repository.entries.first?.body == "second")

        // The lock that follows keeps the entry for the next unlock.
        model.scenePhase(.background)
        rig.clock.advance(120)
        model.scenePhase(.active)
        #expect(model.repository == nil)
        await model.unlock()
        #expect(model.repository?.entries.map(\.body) == ["second"])
    }

    @Test func swipeBlockedWhileDirty() async throws {
        let rig = try Rig()
        let model = rig.model()
        await model.unlock()
        let repository = try #require(model.repository)
        let editor = EditorDraft(repository: repository, entry: nil)
        // A blank new entry has nothing to lose: a swipe may close it.
        #expect(!editor.hasUnsavedChanges)
        editor.text = "  \n "
        #expect(!editor.hasUnsavedChanges)
        // Typed text blocks the swipe until it is saved.
        editor.text = "typed"
        #expect(editor.hasUnsavedChanges)
        #expect(await editor.finish() == .saved)
        #expect(!editor.hasUnsavedChanges)

        // An open entry: no change, a change, the change undone, another day.
        let entry = try #require(repository.entries.first)
        let edit = EditorDraft(repository: repository, entry: entry)
        #expect(!edit.hasUnsavedChanges)
        edit.title = "New title"
        #expect(edit.hasUnsavedChanges)
        // The new entry was saved with its day's title: clearing it is a change too.
        #expect(entry.title == EntryDay.defaultTitle(for: entry.day))
        edit.title = ""
        #expect(edit.hasUnsavedChanges)
        edit.title = entry.title ?? ""
        #expect(!edit.hasUnsavedChanges)
        edit.day = try #require(EntryDay.date(from: "2020-01-02"))
        #expect(edit.hasUnsavedChanges)
        // A save when the app goes inactive counts as saved.
        await edit.appPhaseChanged(.inactive)
        #expect(!edit.hasUnsavedChanges)
    }

    @Test func cancelWithChangesAsks() async throws {
        let rig = try Rig()
        let model = rig.model()
        await model.unlock()
        let repository = try #require(model.repository)
        let editor = EditorDraft(repository: repository, entry: nil)
        #expect(editor.cancel() == .close)
        editor.text = "typed"
        #expect(editor.cancel() == .askToDiscard)
        // Asking changes nothing: the text stays and nothing is saved.
        #expect(editor.text == "typed")
        #expect(repository.entries.isEmpty)
        // After a save while the editor is open, Cancel still asks: it would keep that save without a choice.
        await editor.appPhaseChanged(.inactive)
        #expect(repository.entries.map(\.body) == ["typed"])
        #expect(editor.cancel() == .askToDiscard)
        editor.text = "typed more"
        #expect(editor.cancel() == .askToDiscard)
    }

    @Test func doneRunsOneSaveAtATime() async throws {
        let rig = try Rig()
        let model = rig.model()
        await model.unlock()
        let repository = try #require(model.repository)
        let editor = EditorDraft(repository: repository, entry: nil)
        editor.text = "hello"
        async let a = editor.finish()
        async let b = editor.finish()
        let results = await [a, b]
        #expect(results.filter { if case .saved = $0 { true } else { false } }.count == 1)
        #expect(results.filter { if case .ignored = $0 { true } else { false } }.count == 1)
        #expect(repository.entries.count == 1)
    }

    @Test func entryDayRoundTrips() {
        #expect(EntryDay.string(from: EntryDay.date(from: "2026-12-17")!) == "2026-12-17")
        #expect(EntryDay.date(from: "2026-02-31") == nil)
        #expect(EntryDay.date(from: "nonsense") == nil)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        #expect(calendar.component(.hour, from: EntryDay.date(from: "2026-03-29")!) == 12)
    }

    @Test func entryWrittenAfterMidnightBelongsToTheDayBefore() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: hour, minute: minute)))
        }
        #expect(EntryDay.journalDay(for: try at(18, 1, 30)) == "2026-03-17")
        #expect(EntryDay.journalDay(for: try at(18, 0, 0)) == "2026-03-17")
        #expect(EntryDay.journalDay(for: try at(18, 4, 59)) == "2026-03-17")
        #expect(EntryDay.journalDay(for: try at(18, 5, 0)) == "2026-03-18")
        #expect(EntryDay.journalDay(for: try at(18, 23, 59)) == "2026-03-18")
        #expect(EntryDay.journalDay(for: try at(1, 2)) == "2026-02-28")
    }

    @Test func newEntryAfterMidnightStartsOnTheDayBefore() async throws {
        let rig = try Rig()
        let model = rig.model()
        await model.unlock()
        let repository = try #require(model.repository)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let night = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 1, minute: 30)))
        let editor = EditorDraft(repository: repository, entry: nil, now: night)
        #expect(EntryDay.string(from: editor.day) == "2026-12-17")
        editor.text = "late"
        await editor.appPhaseChanged(.inactive)
        #expect(repository.entries.map(\.day) == ["2026-12-17"])
    }

    // MARK: Reminders

    /// A wall clock that a test can move (`AppModel.currentDate`).
    private final class WallClock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func entry(_ day: String, _ body: String) -> Entry {
        let written = RemindersTests.at("\(day) 21:00")
        return Entry(
            id: UUID(), day: day, timeZone: TimeZone.current.identifier, createdAt: written, updatedAt: written,
            title: "Title \(body)", body: body)
    }

    /// Waits until `condition` holds: the marker and the reminders follow a change of the entries in tasks.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }

    /// Lets the tasks that a change of the entries starts run, then waits for the reschedule of the reminders.
    private func settle(_ model: AppModel) async {
        await model.syncTask?.value
        for _ in 0..<20 { await Task.yield() }
        await model.reminderTask?.value
    }

    @Test func writtenEntryClearsReminders() async throws {
        var rig = try Rig()
        rig.config.reminderSettings = ReminderSettings(dailyEnabled: true, minutes: 1350)
        let model = rig.model(currentDate: { RemindersTests.at("2026-12-18 20:00") })
        await model.unlock()
        await settle(model)
        let center = rig.notifications
        // After the unlock: a reminder for each of the 14 days from today; the marker knows no day.
        #expect(center.pending.count == 14)
        #expect(center.pending.first == "oj.bedtime.2026-12-18")
        #expect(rig.marker.read().days.isEmpty)
        // Today's reminder also came already (the bedtime check sent it).
        center.setDelivered(["oj.bedtime.2026-12-18"])

        // Today's entry is written: today's pending and delivered reminders go, and the marker has the day.
        let repository = try #require(model.repository)
        _ = try await repository.save(entry("2026-12-18", "secret evening"), original: nil)
        #expect(await eventually { center.removedPending.contains("oj.bedtime.2026-12-18") })
        #expect(await eventually { center.removedDelivered.contains("oj.bedtime.2026-12-18") })
        #expect(rig.marker.read().days == ["2026-12-18"])
        await settle(model)
        #expect(!center.pending.contains("oj.bedtime.2026-12-18"))
        #expect(center.delivered.isEmpty)

        // Every later change counts too: an entry for tomorrow removes tomorrow's reminder; its delete brings it back.
        let tomorrow = try await repository.save(entry("2026-12-19", "plans"), original: nil)
        #expect(await eventually { !center.pending.contains("oj.bedtime.2026-12-19") })
        try await repository.delete(tomorrow)
        #expect(await eventually { center.pending.contains("oj.bedtime.2026-12-19") })
        // The reminders hold the date only.
        #expect(!center.added.contains { ($0.title + $0.body).contains("secret") || $0.body.contains("plans") })
        #expect(!(try String(contentsOf: rig.marker.fileURL, encoding: .utf8)).contains("secret"))
    }

    @Test func lockKeepsMarker() async throws {
        let rig = try Rig()
        let center = NotificationCenter()
        let model = rig.model(notificationCenter: center, currentDate: { RemindersTests.at("2026-12-18 20:00") })
        await model.unlock()
        _ = try await #require(model.repository).save(entry("2026-12-18", "secret"), original: nil)
        #expect(await eventually { rig.marker.read().days == ["2026-12-18"] })
        #expect(model.reminders != nil)

        // The lock drops the journal (its entries go empty) but not the marker: the bedtime check reads it locked.
        let reminders = try #require(model.reminders)
        model.lockNow()
        #expect(model.repository == nil && model.reminders == nil)
        await settle(model)
        #expect(rig.marker.read().days == ["2026-12-18"])
        // A Reminders page still open from before the lock changes nothing either.
        reminders.setMinutes(21 * 60)
        await settle(model)
        #expect(rig.marker.read().days == ["2026-12-18"])

        // The same for the iPhone's lock.
        await model.unlock()
        await settle(model)
        center.post(name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        #expect(model.screen == .locked)
        await settle(model)
        #expect(rig.marker.read().days == ["2026-12-18"])
    }

    @Test func remindersLiveWhileUnlocked() async throws {
        let rig = try Rig()
        let model = rig.model(currentDate: { RemindersTests.at("2026-12-18 20:00") })
        #expect(model.reminders == nil)
        await model.unlock()
        let reminders = try #require(model.reminders)
        await settle(model)
        // The daily reminder is off until it is turned on.
        #expect(rig.notifications.pending.isEmpty)
        await reminders.setDaily(true)
        await model.reminderTask?.value
        #expect(rig.notifications.pending.count == 14)
        // "Test now" runs on the app's clock.
        #expect(await reminders.testNow() == .reminded)
        #expect(rig.notifications.added.last?.id == BedtimeCheck.testID)
        #expect(rig.notifications.added.last?.day == "2026-12-18")
        model.lockNow()
        #expect(model.reminders == nil)
        await model.unlock()
        #expect(model.reminders != nil && model.reminders !== reminders)
        #expect(model.reminders?.settings.dailyEnabled == true)
    }

    @Test func backgroundLaunchBeforeFirstUnlockStaysLocked() async throws {
        let rig = try Rig()
        // Before the first unlock after a restart the Keychain refuses every read, as in a background launch for the
        // bedtime check. The secrets are there; they cannot be read yet.
        rig.vault.secretFailure = KeyVaultError.keychain(errSecInteractionNotAllowed)
        let model = rig.model()
        #expect(model.screen == .locked)
        #expect(model.setupFlow == nil)
        // Still not readable: no setup, and no Face ID prompt.
        model.scenePhase(.active)
        #expect(model.screen == .locked && model.setupFlow == nil)
        await model.unlock()
        #expect(model.screen == .locked && model.repository == nil)
        #expect(rig.vault.readsStarted == 0)

        // The iPhone was unlocked: the next foreground routes normally, and the journal opens.
        rig.vault.secretFailure = nil
        model.scenePhase(.background)
        model.scenePhase(.active)
        #expect(model.screen == .locked && model.setupFlow == nil)
        await model.unlock()
        #expect(model.screen == .journal)

        // A setup that is not finished shows only once the Keychain can be read.
        let partial = try Rig()
        try partial.vault.store("", for: .immichAPIKey)
        partial.vault.secretFailure = KeyVaultError.keychain(errSecInteractionNotAllowed)
        let second = partial.model()
        #expect(second.screen == .locked && second.setupFlow == nil)
        partial.vault.secretFailure = nil
        second.scenePhase(.active)
        #expect(second.screen == .setup)
        #expect(second.setupFlow?.step == .immich)
        // A secret that is not stored is not a failure: setup at once.
        let missing = try Rig(setUp: false)
        #expect(missing.model().screen == .setup)
    }

    /// Before the first unlock, UserDefaults reads as empty too: a process started then (a background launch for the
    /// bedtime check) read "Lock after" and "Appearance" as their defaults. Once the iPhone was unlocked, they come from
    /// what is stored.
    @Test func backgroundLaunchReadsSettingsAgainAfterFirstUnlock() async throws {
        let rig = try Rig()
        rig.vault.secretFailure = KeyVaultError.keychain(errSecInteractionNotAllowed)
        let model = rig.model()
        #expect(model.lock.lockAfter == 60)
        #expect(model.appearance == .system)

        // The iPhone was unlocked: the stored settings can be read now.
        var stored = rig.config
        stored.lockAfter = 0
        stored.appearance = .dark
        rig.vault.secretFailure = nil
        model.scenePhase(.background)
        model.scenePhase(.active)
        #expect(model.lock.lockAfter == 0)
        #expect(model.appearance == .dark)
        await model.unlock()
        #expect(model.screen == .journal)
        #expect(model.lock.lockAfter == 0)
    }

    @Test func waitingDayExpiresWhenTheJournalDayChanges() async throws {
        let rig = try Rig()
        let wall = WallClock(RemindersTests.at("2026-12-18 23:00"))
        let model = rig.model(currentDate: { wall.now })
        // A reminder tap while the journal is locked, then Face ID is cancelled: the day waits.
        model.open(day: "2026-12-18")
        // Still the journal day of the 18th after midnight: it opens.
        wall.now = RemindersTests.at("2026-12-19 01:30")
        await model.unlock()
        #expect(model.habitRoute == .newEntry(day: "2026-12-18"))
        model.clearRoute()
        model.lockNow()

        // The next morning the waiting day is dropped, and it does not come back.
        model.open(day: "2026-12-18")
        wall.now = RemindersTests.at("2026-12-19 09:00")
        await model.unlock()
        #expect(model.habitRoute == nil)
        model.lockNow()
        await model.unlock()
        #expect(model.habitRoute == nil)

        // A route not shown when the journal locks keeps the journal day it was asked on.
        model.open(day: "2026-12-17")
        #expect(model.habitRoute == .newEntry(day: "2026-12-17"))
        model.lockNow()
        await model.unlock()
        #expect(model.habitRoute == .newEntry(day: "2026-12-17"))
        model.lockNow()
        wall.now = RemindersTests.at("2026-12-20 09:00")
        await model.unlock()
        #expect(model.habitRoute == nil)
    }

    // MARK: Home address

    /// Records the address of each API the model makes, and answers like one shared server.
    private final class AddressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _urls: [URL] = []
        private var _proven = true
        var urls: [URL] { lock.withLock { _urls } }
        var proven: Bool {
            get { lock.withLock { _proven } }
            set { lock.withLock { _proven = newValue } }
        }
        func append(_ url: URL) { lock.withLock { _urls.append(url) } }
    }

    private let away = URL(string: "https://journal.example.test")!
    private let home = URL(string: "http://journal.local:8097")!

    private func homeModel(_ rig: Rig, log: AddressLog) -> AppModel {
        let api = rig.api
        let endpoints = EndpointFactory(
            makeServerProof: { _, _ in { _ in log.proven } }, immichPing: { _ in true })
        return AppModel(
            vault: rig.vault, config: rig.config, storeDirectory: rig.directory,
            makeAPI: { url, _ in log.append(url); return api }, makeKeyringServer: { _, _ in api },
            endpoints: endpoints,
            now: { rig.clock.instant }, notificationCenter: NotificationCenter(),
            notifications: FakeNotifications(), marker: .temporary(), moodInferrer: nil)
    }

    @Test func syncUsesTheProvenHomeAddress() async throws {
        var rig = try Rig()
        rig.config.serverHomeURL = home
        rig.config.deviceId = "0123456789abcdef0123456789abcdef"
        let log = AddressLog()
        let model = homeModel(rig, log: log)
        await model.unlock()
        await model.syncTask?.value
        #expect(model.lastSyncError == nil)
        #expect(!log.urls.isEmpty)
        #expect(log.urls.allSatisfy { $0 == home })
    }

    @Test func unprovenHomeSyncsAway() async throws {
        var rig = try Rig()
        rig.config.serverHomeURL = home
        rig.config.deviceId = "0123456789abcdef0123456789abcdef"
        let log = AddressLog()
        log.proven = false
        let model = homeModel(rig, log: log)
        await model.unlock()
        await model.syncTask?.value
        #expect(!log.urls.isEmpty)
        #expect(log.urls.allSatisfy { $0 == away })
    }

    @Test func networkChangeProvesAgainAndSyncs() async throws {
        var rig = try Rig()
        rig.config.serverHomeURL = home
        rig.config.deviceId = "0123456789abcdef0123456789abcdef"
        let log = AddressLog()
        let model = homeModel(rig, log: log)
        await model.unlock()
        await model.syncTask?.value
        #expect(log.urls.last == home)

        // The iPhone left home: the next proof fails. Within five minutes only a network change makes the app ask.
        log.proven = false
        let before = model.syncTask
        model.networkChanged()
        let sync = try #require(model.syncTask)
        #expect(sync != before)
        await sync.value
        #expect(log.urls.last == away)

        // Locked: the choice is dropped, but no sync starts.
        model.lockNow()
        #expect(await model.serverSelector?.lastChoice == away)
        let count = log.urls.count
        let locked = model.syncTask
        model.networkChanged()
        #expect(await model.serverSelector?.lastChoice == nil)
        #expect(model.syncTask == locked)
        #expect(log.urls.count == count)
    }

    @Test func setupAndRecoveryFollowTheNetwork() throws {
        let model = try Rig(setUp: false).model()
        #expect(model.setupFlow?.network === model.network)
        let ready = try Rig().model()
        ready.beginRecovery()
        #expect(ready.recoveryFlow?.network === ready.network)
    }

    @Test func savingAddressesSyncsAnOpenJournal() async throws {
        var rig = try Rig()
        rig.config.deviceId = "0123456789abcdef0123456789abcdef"
        let log = AddressLog()
        let model = homeModel(rig, log: log)
        await model.unlock()
        await model.syncTask?.value
        #expect(log.urls.last == away)
        let before = model.syncTask
        let addresses = try #require(model.makeAddressesModel())
        addresses.serverHome = "http://journal.local:8097"
        #expect(await addresses.save() == .saved)
        let sync = try #require(model.syncTask)
        #expect(sync != before)
        await sync.value
        #expect(log.urls.last == home)
        #expect(model.syncNote == nil)
    }

    @Test func becomingActiveProvesAgain() async throws {
        var rig = try Rig()
        rig.config.serverHomeURL = home
        rig.config.deviceId = "0123456789abcdef0123456789abcdef"
        let log = AddressLog()
        let model = homeModel(rig, log: log)
        await model.unlock()
        await model.syncTask?.value
        #expect(log.urls.last == home)
        // A short trip to the background keeps the journal open, but the iPhone may be on another network now.
        log.proven = false
        model.scenePhase(.background)
        rig.clock.advance(5)
        model.scenePhase(.active)
        #expect(model.screen == .journal)
        #expect(await model.serverSelector?.lastChoice == nil)
        await model.refresh()
        #expect(log.urls.last == away)
    }

    @Test func addressesSheetShowsTheStoredAddresses() async throws {
        var rig = try Rig()
        rig.config.serverHomeURL = home
        let model = homeModel(rig, log: AddressLog())
        let addresses = try #require(model.makeAddressesModel())
        #expect(addresses.serverAway == away)
        #expect(addresses.immichAway == URL(string: "https://immich.example.test"))
        #expect(addresses.serverHome == "http://journal.local:8097")
        #expect(addresses.immichHome == "")
        // Not set up: no sheet.
        #expect(try Rig(setUp: false).model().makeAddressesModel() == nil)
    }

    @Test func lockAfterIsClamped() {
        #expect(AppModel.clampedLockAfter(.nan) == 60)
        #expect(AppModel.clampedLockAfter(.infinity) == 60)
        #expect(AppModel.clampedLockAfter(-1) == 60)
        #expect(AppModel.clampedLockAfter(0) == 0)
        #expect(AppModel.clampedLockAfter(120) == 120)
        #expect(AppModel.clampedLockAfter(99_999) == 3600)
    }

    // MARK: Settings

    private func countingModel(_ rig: Rig, api: CountingAPI, wall: WallClock) -> AppModel {
        AppModel(
            vault: rig.vault, config: rig.config, storeDirectory: rig.directory, makeAPI: { _, _ in api },
            makeKeyringServer: { _, _ in InMemoryJournalAPI() }, now: { rig.clock.instant },
            biometryLockedOut: { false }, currentDate: { wall.now },
            notificationCenter: NotificationCenter(),
            notifications: FakeNotifications(), marker: .temporary(), moodInferrer: nil)
    }

    @Test func lastSyncedAtSetOnGoodSync() async throws {
        let rig = try Rig()
        let api = CountingAPI()
        let wall = WallClock(RemindersTests.at("2026-12-18 21:00"))
        let model = countingModel(rig, api: api, wall: wall)
        #expect(model.lastSyncedAt == nil)
        await model.unlock()
        await model.syncTask?.value
        #expect(model.lastSyncedAt == RemindersTests.at("2026-12-18 21:00"))

        // A failed sync after it keeps the time of the good one.
        await api.setOffline(true)
        wall.now = RemindersTests.at("2026-12-18 21:05")
        await model.refresh()
        #expect(model.lastSyncError != nil)
        #expect(model.lastSyncedAt == RemindersTests.at("2026-12-18 21:00"))

        // The next good sync moves it.
        await api.setOffline(false)
        wall.now = RemindersTests.at("2026-12-18 21:10")
        await model.refresh()
        #expect(model.lastSyncError == nil)
        #expect(model.lastSyncedAt == RemindersTests.at("2026-12-18 21:10"))
    }

    /// Back in the foreground before `lockAfter` (2a M13): the open journal syncs at once.
    @Test func foregroundWithoutLockSyncs() async throws {
        let rig = try Rig()
        let api = CountingAPI()
        let model = countingModel(rig, api: api, wall: WallClock(RemindersTests.at("2026-12-18 21:00")))
        model.scenePhase(.active)
        await model.unlock()
        await model.syncTask?.value
        let pulls = await api.pulls
        #expect(pulls > 0)

        model.scenePhase(.inactive)
        model.scenePhase(.background)
        rig.clock.advance(10)
        model.scenePhase(.inactive)
        model.scenePhase(.active)
        #expect(model.screen == .journal)
        await model.syncTask?.value
        #expect(await api.pulls == pulls + 1)

        // Only a return from the background syncs (not a notification banner or Control Center).
        model.scenePhase(.inactive)
        model.scenePhase(.active)
        await model.syncTask?.value
        #expect(await api.pulls == pulls + 1)

        // Locked in the background: no sync, Face ID is asked again.
        model.scenePhase(.background)
        rig.clock.advance(120)
        model.scenePhase(.active)
        #expect(model.screen == .locked)
        await model.syncTask?.value
        #expect(await api.pulls == pulls + 1)
    }

    /// The Keychain cannot be read while the app is in front (Task 2 keeps it locked): the lock screen says so, and the
    /// next good unlock clears it.
    @Test func keychainReadFailureShowsLockMessage() async throws {
        let rig = try Rig()
        rig.vault.secretFailure = KeyVaultError.keychain(errSecInteractionNotAllowed)
        let model = rig.model()
        #expect(model.screen == .locked)
        #expect(model.lock.lockoutMessage == nil)
        await model.unlock()
        #expect(model.screen == .locked && model.repository == nil)
        #expect(model.lock.lockoutMessage == "Could not read this iPhone's Keychain.")

        rig.vault.secretFailure = nil
        await model.unlock()
        #expect(model.screen == .journal)
        #expect(model.lock.lockoutMessage == nil)
    }
}

/// The in-memory server, with a count of the pulls and an offline switch.
private actor CountingAPI: JournalAPI {
    private let server = InMemoryJournalAPI()
    private(set) var pulls = 0
    private var offline = false

    func setOffline(_ value: Bool) { offline = value }

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        pulls += 1
        if offline { throw URLError(.notConnectedToInternet) }
        return try await server.allChanges(since: since, beforeNextPage: beforeNextPage)
    }
    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        pulls += 1
        if offline { throw URLError(.notConnectedToInternet) }
        return try await server.changePages(since: since, beforeNextPage: beforeNextPage)
    }
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        if offline { throw URLError(.notConnectedToInternet) }
        return try await server.putEntry(id: id, revision: revision, blob: blob)
    }
}

private struct UnauthorizedAPI: JournalAPI {
    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        throw OpenJournalAPIError.unauthorized
    }
    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        throw OpenJournalAPIError.unauthorized
    }
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        throw OpenJournalAPIError.unauthorized
    }
}

private struct OfflineAPI: JournalAPI {
    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        throw URLError(.notConnectedToInternet)
    }
    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        throw URLError(.notConnectedToInternet)
    }
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        throw URLError(.notConnectedToInternet)
    }
}

private actor GateAPI: JournalAPI {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private(set) var calls = 0

    func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (changes: [Change], cursor: Int64, feedId: String)
    {
        calls += 1
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
        return ([], since, "00112233445566778899aabbccddeeff")
    }
    func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
        -> (pages: [ChangesPage], feedId: String)
    {
        let feed = try await allChanges(since: since, beforeNextPage: beforeNextPage)
        let page = ChangesPage(changes: feed.changes, cursor: feed.cursor, more: false, feedId: feed.feedId)
        return ([page], feed.feedId)
    }
    func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
        throw URLError(.notConnectedToInternet)
    }
    func release() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
