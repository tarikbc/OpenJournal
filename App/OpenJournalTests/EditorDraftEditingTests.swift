import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The full editor's draft: media kept in order and changed by position, photos from the photo picker, places, and the
/// journal day.
@MainActor
struct EditorDraftEditingTests {
    static let noon = LibraryPhotosTests.noon

    static func immich(_ n: Int, type: MediaType = .photo) -> MediaRef {
        MediaRef(link: .immich(assetId: String(format: "6f1c2a50-%04d-4a8e-9c1d-000000000000", n)), type: type)
    }

    static func pending(_ id: String, sha1: String = ImmichFixtures.checksum(4)) -> MediaRef {
        MediaRef(
            link: .pending(
                PendingPhoto(
                    localIdentifier: id, sha1Base64: sha1, capturedAt: noon, pixelWidth: 4032, pixelHeight: 3024)),
            type: .photo)
    }

    /// Every byte of the store folder, to check that nothing is there in plain form.
    static func storedBytes(_ journal: TestJournal) -> Data {
        var bytes = Data()
        let files = FileManager.default.enumerator(at: journal.folder.url, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            if let data = try? Data(contentsOf: url) { bytes.append(data) }
        }
        return bytes
    }

    @Test func mediaAddRemoveAndOrderByPosition() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let a = Self.immich(1)
        let b = Self.pending("B/L0/001")
        let c = Self.immich(3, type: .video)
        let draft = EditorDraft(repository: repository, entry: nil, media: [a, b, c])
        #expect(draft.media == [a, b, c])

        // A drop on another item takes its place: to the right, then back to the left.
        draft.moveMedia(from: 0, to: 2)
        #expect(draft.media == [b, c, a])
        draft.moveMedia(from: 2, to: 0)
        #expect(draft.media == [a, b, c])
        // One step left or right; nothing past the ends.
        draft.moveMedia(at: 2, by: -1)
        #expect(draft.media == [a, c, b])
        #expect(!draft.canMoveMedia(at: 0, by: -1))
        #expect(!draft.canMoveMedia(at: 2, by: 1))
        draft.moveMedia(at: 2, by: 1)
        draft.moveMedia(at: 0, by: -1)
        #expect(draft.media == [a, c, b])
        // Adding skips a link that is there already.
        let twin = Self.immich(4)
        draft.add(media: [twin, a], places: [])
        #expect(draft.media == [a, c, b, twin])
        draft.removeMedia(at: 0)
        #expect(draft.media == [c, b, twin])
        // A position that is not there changes nothing.
        draft.removeMedia(at: 3)
        draft.removeMedia(at: -1)
        draft.moveMedia(from: 5, to: 0)
        draft.moveMedia(from: 0, to: 3)
        #expect(draft.media == [c, b, twin])

        // A drag carries a token that means nothing outside the editor: no asset id, no photo identifier.
        let token = draft.dragToken(forMediaAt: 1)
        #expect(token == draft.dragToken(forMediaAt: 1))
        #expect(!token.contains("B/L0/001") && !token.contains("6f1c2a50"))
        #expect(draft.mediaIndex(forDragToken: token) == 1)
        #expect(draft.mediaIndex(forDragToken: "B/L0/001") == nil)
        #expect(draft.mediaIndex(forDragToken: draft.dragToken(forMediaAt: 7)) == nil)
        // Another editor's token names nothing here.
        let other = EditorDraft(repository: repository, entry: nil, media: [a, b])
        #expect(draft.mediaIndex(forDragToken: other.dragToken(forMediaAt: 1)) == nil)

        // The order is what is saved.
        #expect(await draft.finish() == .saved)
        #expect(repository.entries.first?.media == [c, b, twin])
        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries.first?.media == [c, b, twin])
        // A photo-only entry has no text and is valid. Its title is its day's default.
        #expect(reopened.entries.first?.body == "")
        let photoOnly = try #require(reopened.entries.first)
        #expect(photoOnly.title == EntryDay.defaultTitle(for: photoOnly.day))

        // Removing all photos of a photo-only entry leaves nothing to save: Done is off.
        let saved = try #require(repository.entries.first)
        let edit = EditorDraft(repository: repository, entry: saved)
        while !edit.media.isEmpty { edit.removeMedia(at: 0) }
        #expect(edit.hasUnsavedChanges)
        #expect(!edit.canFinish)
    }

    @Test func sameLinkTwiceStaysApart() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let a = Self.immich(1)
        let b = Self.pending("B/L0/001")
        // An entry with one photo twice (from an older version or another device).
        let entry = try await repository.save(
            Entry(
                id: UUID(), day: "2026-12-10", timeZone: "UTC", createdAt: Date(), updatedAt: Date(), body: "twice",
                media: [a, b, a]),
            original: nil)
        let draft = EditorDraft(repository: repository, entry: entry)

        // The media row keys each tile by its position and link: no two tiles share an id.
        let tiles = EditorView.tiles(draft.media)
        #expect(Set(tiles.map(\.id)).count == 3)
        #expect(tiles.map(\.index) == [0, 1, 2])
        // Move and remove change that one tile only.
        draft.moveMedia(at: 2, by: -1)
        #expect(draft.media == [a, a, b])
        draft.moveMedia(from: 0, to: 2)
        #expect(draft.media == [a, b, a])
        draft.removeMedia(at: 2)
        #expect(draft.media == [a, b])
        #expect(await draft.finish() == .saved)
        #expect(repository.entries.first?.media == [a, b])
    }

    @Test func libraryPicksBecomeImmichOrPendingLinksInsideTheEntry() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let backedUp = LibraryPhotosTests.asset("BACKED-UP/L0/001", type: .livePhoto)
        let onlyHere = LibraryPhotosTests.asset("ONLY-HERE/L0/001", type: .video, width: 1920, height: 1080)
        let fake = FakePhotoLibrary(
            access: .notDetermined, granted: .full,
            items: [
                .init(asset: backedUp, original: [Data("abc".utf8)]),
                .init(asset: onlyHere, original: [Data("xyz".utf8)]),
                .init(asset: LibraryPhotosTests.asset("ICLOUD/L0/001"), original: nil),
            ])
        let library = LibraryPhotos(library: fake, cacheFile: folder.url.appendingPathComponent("c.json"))
        let immichId = UUID().uuidString.lowercased()
        let immich = FakeImmichSearch(assets: [
            ImmichFixtures.asset(id: immichId, checksum: "qZk+NkcGgWq6PiVxeFDCbJzQ2J0=", takenAt: Self.noon)
        ])

        let draft = EditorDraft(repository: repository, entry: nil)
        // Picked in this order: the one only here, an unknown one, the backed-up one, one that cannot be read.
        let result = await draft.addFromLibrary(
            ["ONLY-HERE/L0/001", "GONE/L0/001", "BACKED-UP/L0/001", "ICLOUD/L0/001"], library: library,
            immich: immich)
        #expect(result == LibraryAddResult(added: 2, failed: 2, noAccess: false, limited: false))
        // Photo access is asked once, at the first pick.
        #expect(fake.accessRequests == 1)
        #expect(draft.addingFromLibrary == 0)
        let pending = PendingPhoto(
            localIdentifier: "ONLY-HERE/L0/001", sha1Base64: LibraryPhotosTests.sha1(Data("xyz".utf8)),
            capturedAt: Self.noon, pixelWidth: 1920, pixelHeight: 1080)
        // Immich has the same file: an Immich link. Not in Immich: a pending link with the SHA-1. In the order picked.
        #expect(draft.media == [
            MediaRef(link: .pending(pending), type: .video),
            MediaRef(link: .immich(assetId: immichId), type: .livePhoto),
        ])
        // The same photo again is not added twice.
        let again = await draft.addFromLibrary(["ONLY-HERE/L0/001"], library: library, immich: immich)
        #expect(again.added == 0 && again.failed == 0)
        #expect(draft.media.count == 2)

        // Saved inside the sealed entry: the reopened journal reads the pending link; nothing on disk shows it.
        #expect(await draft.finish() == .saved)
        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries.first?.media == draft.media)
        let bytes = Self.storedBytes(journal)
        for secret in ["ONLY-HERE/L0/001", pending.sha1Base64, immichId] {
            #expect(bytes.range(of: Data(secret.utf8)) == nil)
        }

        // No access: nothing is read, and the editor says so.
        let denied = LibraryPhotos(
            library: FakePhotoLibrary(access: .denied, items: [.init(asset: onlyHere, original: [Data("x".utf8)])]),
            cacheFile: folder.url.appendingPathComponent("d.json"))
        let refused = await EditorDraft(repository: repository, entry: nil)
            .addFromLibrary(["ONLY-HERE/L0/001"], library: denied, immich: immich)
        #expect(refused == LibraryAddResult(added: 0, failed: 1, noAccess: true, limited: false))
        // Limited access: a photo outside the chosen ones cannot be read; the editor offers to choose more.
        let limited = LibraryPhotos(
            library: FakePhotoLibrary(access: .limited, items: [.init(asset: onlyHere, original: [Data("x".utf8)])]),
            cacheFile: folder.url.appendingPathComponent("l.json"))
        let some = await EditorDraft(repository: repository, entry: nil)
            .addFromLibrary(["ONLY-HERE/L0/001", "OTHER/L0/001"], library: limited, immich: nil)
        #expect(some == LibraryAddResult(added: 1, failed: 1, noAccess: false, limited: true))
    }

    @Test func silentImmichGivesAPendingLinkAfterTheDeadline() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let asset = LibraryPhotosTests.asset("NOW/L0/001")
        let library = LibraryPhotos(
            library: FakePhotoLibrary(items: [.init(asset: asset, original: [Data("abc".utf8)])]),
            cacheFile: folder.url.appendingPathComponent("c.json"), immichDeadline: .milliseconds(50))
        // Immich has the file but does not answer (a network that drops the packets).
        let gate = TestGate()
        let immich = FakeImmichSearch(
            assets: [ImmichFixtures.asset(checksum: "qZk+NkcGgWq6PiVxeFDCbJzQ2J0=", takenAt: Self.noon)],
            duringChecksumSearch: { await gate.wait() })
        let started = ContinuousClock.now
        let ref = try await library.mediaRef(for: asset, immich: immich)
        #expect(ref.link.isPending)
        #expect(started.duration(to: .now) < .seconds(5))
        gate.open()
    }

    @Test func silentImmichHoldsThePicksBackOnce() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let ids = (1...6).map { String(format: "PICK/L0/%03d", $0) }
        let items = ids.enumerated().map { index, id in
            FakePhotoLibrary.Item(
                asset: LibraryPhotosTests.asset(id, at: Self.noon.addingTimeInterval(Double(index) * 10)),
                original: [Data(id.utf8)])
        }
        let library = LibraryPhotos(
            library: FakePhotoLibrary(items: items), cacheFile: folder.url.appendingPathComponent("c.json"),
            immichDeadline: .milliseconds(300))
        // Immich does not answer (a network that drops the packets).
        let gate = TestGate()
        let immich = FakeImmichSearch(duringChecksumSearch: { await gate.wait() })

        let draft = EditorDraft(repository: repository, entry: nil)
        let started = ContinuousClock.now
        let result = await draft.addFromLibrary(ids, library: library, immich: immich)
        let took = started.duration(to: .now)
        gate.open()

        // Six pending links, in the order picked, after one wait for Immich: one search for all six checksums.
        #expect(result == LibraryAddResult(added: 6))
        #expect(draft.media.map { if case .pending(let photo) = $0.link { photo.localIdentifier } else { "" } } == ids)
        #expect(immich.checksumCalls.count == 1)
        #expect(immich.checksumCalls.first?.count == 6)
        #expect(took < .milliseconds(1500))
    }

    /// Cancel asks first whenever something could be lost or kept without a choice: an autosave while the editor was
    /// open (Cancel would keep it), or photos still being added (Cancel would drop them). "Keep changes" is Done.
    @Test func cancelAsksAfterAnAutosaveOrWhilePhotosAreAdding() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let repository = journal.repository
        try await repository.load()

        // Saved when the app left the foreground, nothing changed since: Cancel asks; "Keep changes" keeps it.
        let saved = EditorDraft(repository: repository, entry: nil)
        saved.text = "Half a thought"
        await saved.appPhaseChanged(.inactive)
        #expect(saved.savedWhileOpen && !saved.hasUnsavedChanges)
        #expect(saved.cancel() == .askToDiscard)
        // A swipe down asks the same way: it is blocked, so only Cancel's question closes the editor.
        #expect(saved.asksBeforeClosing)
        #expect(await saved.finish() == .saved)
        #expect(repository.entries.map(\.body) == ["Half a thought"])

        // Only photos being added: Cancel asks; Discard drops them, and nothing is saved.
        let gate = TestGate()
        let library = LibraryPhotos(
            library: FakePhotoLibrary(
                items: [.init(asset: LibraryPhotosTests.asset("SLOW/L0/001"), original: [Data("abc".utf8)])],
                beforeRead: { await gate.wait() }),
            cacheFile: folder.url.appendingPathComponent("c.json"))
        let photos = EditorDraft(repository: repository, entry: nil)
        let adding = Task { await photos.addFromLibrary(["SLOW/L0/001"], library: library, immich: nil) }
        #expect(await eventually { photos.addingFromLibrary == 1 })
        #expect(!photos.hasUnsavedChanges)
        #expect(photos.cancel() == .askToDiscard)
        #expect(photos.asksBeforeClosing)
        #expect(
            EditorView.discardNote(isNew: true, savedWhileOpen: false, addingPhotos: true)
                == "Photos are still being added.")
        #expect(
            EditorView.discardNote(isNew: true, savedWhileOpen: true, addingPhotos: true)
                == "This entry was saved when you left the app. Discard deletes it. Photos are still being added.")
        #expect(!EditorDraft(repository: repository, entry: nil).asksBeforeClosing)
        #expect(await photos.discard() == .discarded)
        gate.open()
        _ = await adding.value
        await photos.appPhaseChanged(.background)
        #expect(repository.entries.count == 1)
    }

    @Test func doneWaitsForPhotosStillBeingAdded() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        // The original is read slowly (a large video, or one that comes from iCloud).
        let gate = TestGate()
        let library = LibraryPhotos(
            library: FakePhotoLibrary(
                items: [
                    .init(asset: LibraryPhotosTests.asset("SLOW/L0/001"), original: [Data("abc".utf8)]),
                    .init(asset: LibraryPhotosTests.asset("BROKEN/L0/001"), original: nil),
                ],
                beforeRead: { await gate.wait() }),
            cacheFile: folder.url.appendingPathComponent("c.json"))

        let draft = EditorDraft(repository: repository, entry: nil)
        draft.text = "Beach day"
        let adding = Task { await draft.addFromLibrary(["SLOW/L0/001"], library: library, immich: nil) }
        #expect(await eventually { draft.addingFromLibrary == 1 })
        // Done while the photo is added: it waits, and shows that it waits; nothing is saved yet.
        let done = Task { await draft.finish() }
        #expect(await eventually { draft.isWaitingForPhotos })
        #expect(!draft.canFinish)
        try await Task.sleep(for: .milliseconds(50))
        #expect(repository.entries.isEmpty)
        // The photo is ready: it is in the save.
        gate.open()
        #expect(await done.value == .saved)
        #expect(await adding.value.added == 1)
        let saved = try #require(repository.entries.first)
        #expect(saved.body == "Beach day")
        #expect(saved.media.map(\.link) == draft.media.map(\.link))
        #expect(saved.media.count == 1)
        #expect(!draft.hasUnsavedChanges && !draft.isWaitingForPhotos)

        // New entries with only photos being added: Done is on. It saves once they are in; when every one of them
        // fails, nothing is saved and the editor stays open.
        let secondGate = TestGate()
        let slow = LibraryPhotos(
            library: FakePhotoLibrary(
                items: [
                    .init(asset: LibraryPhotosTests.asset("SLOW/L0/001"), original: [Data("abc".utf8)]),
                    .init(asset: LibraryPhotosTests.asset("BROKEN/L0/001"), original: nil),
                ],
                beforeRead: { await secondGate.wait() }),
            cacheFile: folder.url.appendingPathComponent("d.json"))
        let photosOnly = EditorDraft(repository: repository, entry: nil)
        let failing = EditorDraft(repository: repository, entry: nil)
        #expect(!photosOnly.canFinish && !failing.canFinish)
        let added = Task { await photosOnly.addFromLibrary(["SLOW/L0/001"], library: slow, immich: nil) }
        let failed = Task { await failing.addFromLibrary(["BROKEN/L0/001"], library: slow, immich: nil) }
        #expect(await eventually { photosOnly.addingFromLibrary == 1 && failing.addingFromLibrary == 1 })
        #expect(photosOnly.canFinish && failing.canFinish)
        let photosDone = Task { await photosOnly.finish() }
        let failingDone = Task { await failing.finish() }
        #expect(await eventually { photosOnly.isWaitingForPhotos && failing.isWaitingForPhotos })
        secondGate.open()
        #expect(await photosDone.value == .saved)
        #expect(await failingDone.value == .ignored)
        #expect(await added.value.added == 1)
        #expect(await failed.value.failed == 1)
        #expect(repository.entries.count == 2)
        #expect(repository.entries.contains { $0.id == photosOnly.entryID && $0.media.count == 1 })
    }

    @Test func discardUndoesWhatWasSavedWhileOpen() async throws {
        let api = InMemoryJournalAPI()
        let key = JournalKey.generate()
        let phone = try TestJournal(api: api, key: key)
        let ipad = try TestJournal(api: api, key: key)
        defer {
            phone.cleanUp()
            ipad.cleanUp()
        }
        let repository = phone.repository
        try await repository.load()

        // A new entry: a permission prompt makes the app inactive, and that save stores the entry; then a photo comes.
        let new = EditorDraft(repository: repository, entry: nil)
        new.text = "Half a thought"
        await new.appPhaseChanged(.inactive)
        #expect(repository.entries.map(\.body) == ["Half a thought"])
        #expect(new.savedWhileOpen)
        new.media = [Self.immich(1)]
        #expect(new.cancel() == .askToDiscard)
        #expect(EditorView.discardNote(isNew: true, savedWhileOpen: new.savedWhileOpen)
            == "This entry was saved when you left the app. Discard deletes it.")
        // Discard: the stored entry goes too, and nothing saves the draft afterwards (background, lock, Done).
        #expect(await new.discard() == .discarded)
        #expect(repository.entries.isEmpty)
        #expect(!new.hasChangesToKeep)
        await new.appPhaseChanged(.background)
        try await new.save()
        #expect(await new.finish() == .ignored)
        #expect(repository.entries.isEmpty)
        let reopened = phone.reopened()
        try await reopened.load()
        #expect(reopened.entries.isEmpty)

        // An entry that was there: the save while open changed it; Discard puts back the version the editor opened.
        let place = Place(name: "Square", latitude: 1, longitude: 2, source: .search)
        let entry = try await repository.save(
            Entry(
                id: UUID(), day: "2026-12-10", timeZone: "UTC", createdAt: Date(), updatedAt: Date(), title: "Walk",
                body: "Before", media: [Self.immich(2)], places: [place]),
            original: nil)
        let edit = EditorDraft(repository: repository, entry: entry)
        #expect(!edit.savedWhileOpen)
        #expect(EditorView.discardNote(isNew: false, savedWhileOpen: edit.savedWhileOpen) == nil)
        edit.title = "Run"
        edit.text = "After"
        edit.media = []
        edit.places = []
        edit.pickDay(try #require(EntryDay.date(from: "2026-12-01")))
        await edit.appPhaseChanged(.inactive)
        #expect(repository.entries.first?.body == "After")
        edit.text = "After, and more"
        #expect(EditorView.discardNote(isNew: false, savedWhileOpen: edit.savedWhileOpen)
            == "Changes were saved when you left the app. Discard puts the entry back as it was.")
        #expect(await edit.discard() == .discarded)
        #expect(repository.entries.count == 1)
        let back = try #require(repository.entries.first)
        #expect(back.id == entry.id && back.conflictOf == nil)
        #expect(back.title == "Walk" && back.body == "Before" && back.day == "2026-12-10")
        #expect(back.media == entry.media && back.places == entry.places)

        // Nothing stored while open: Discard changes nothing.
        let untouched = EditorDraft(repository: repository, entry: back)
        untouched.text = "typed"
        #expect(await untouched.discard() == .discarded)
        #expect(repository.entries == [back])

        // The entry changed on another device after the save here: nothing is put back; the newest version stays.
        let shared = EditorDraft(repository: repository, entry: back)
        shared.text = "Mine"
        await shared.appPhaseChanged(.inactive)
        _ = await repository.sync()
        _ = await ipad.repository.sync()
        let onIPad = try #require(ipad.repository.entries.first { $0.id == entry.id })
        var fromIPad = onIPad
        fromIPad.body = "From the iPad"
        _ = try await ipad.repository.save(fromIPad, original: onIPad)
        _ = await ipad.repository.sync()
        _ = await repository.sync()
        #expect(repository.entries.first { $0.id == entry.id }?.body == "From the iPad")
        #expect(await shared.discard() == .kept)
        #expect(repository.entries.count == 1)
        #expect(repository.entries.first?.body == "From the iPad")
    }

    @Test func placeChipSaved() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let market = Place(
            name: "Pinheirosmarketplace", address: "Pinheiros", latitude: -23.5617, longitude: -46.6917,
            source: .search)
        let here = Place(name: "23.5573° S, 46.6834° W", latitude: -23.5573, longitude: -46.6834, source: .current)

        // A place alone is a valid entry.
        let draft = EditorDraft(repository: repository, entry: nil)
        draft.addPlace(market)
        // The same name again (other case, accents, spaces) is not added twice.
        var same = market
        same.name = " PINHEIROSMARKETPLACE "
        draft.addPlace(same)
        draft.addPlace(here)
        #expect(draft.places == [market, here])
        #expect(draft.canFinish)
        draft.removePlace(here)
        #expect(draft.places == [market])
        #expect(await draft.finish() == .saved)

        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries.first?.places == [market])
        // Coordinates and names live only inside the sealed entry.
        let bytes = Self.storedBytes(journal)
        for secret in ["Pinheirosmarketplace", "-23.5617", "-46.6917"] {
            #expect(bytes.range(of: Data(secret.utf8)) == nil)
        }
    }

    @Test func dayPickerOffersPastJournalDaysOnly() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let night = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 1, minute: 30)))

        // At 01:30 the entry is about the day before, and that is the latest day offered.
        let draft = EditorDraft(repository: repository, entry: nil, now: night)
        #expect(EntryDay.string(from: draft.day) == "2026-12-17")
        #expect(draft.latestDay == "2026-12-17")
        #expect(EntryDay.string(from: draft.latestDate) == "2026-12-17")
        // A forgotten day years ago is fine.
        draft.pickDay(try #require(EntryDay.date(from: "2013-05-01")))
        #expect(EntryDay.string(from: draft.day) == "2013-05-01")
        // The future is not: it becomes the latest day.
        draft.pickDay(try #require(EntryDay.date(from: "2026-12-25")))
        #expect(EntryDay.string(from: draft.day) == "2026-12-17")
        draft.pickDay(try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 23))))
        #expect(EntryDay.string(from: draft.day) == "2026-12-17")
        // Any time of a picked day gives that day.
        draft.pickDay(try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 0, minute: 5))))
        #expect(EntryDay.string(from: draft.day) == "2026-12-03")
        draft.text = "Forgot to write this one."
        #expect(await draft.finish() == .saved)
        #expect(repository.entries.first?.day == "2026-12-03")

        // An entry written on another device on a later day keeps its own day as the latest.
        let later = try await repository.save(
            Entry(id: UUID(), day: "2026-12-19", timeZone: "Pacific/Kiritimati", createdAt: night, updatedAt: night,
                  body: "ahead"),
            original: nil)
        let edit = EditorDraft(repository: repository, entry: later, now: night)
        #expect(edit.latestDay == "2026-12-19")
        #expect(!edit.hasUnsavedChanges)
    }

    // MARK: Default title

    /// The tests pin the language: the iPhone's own language gives other names.
    static let british = Locale(identifier: "en_GB")

    /// `day` at `hour`:`minute` on this iPhone's clock.
    static func local(_ day: String, _ hour: Int, _ minute: Int = 0) throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let noon = try #require(EntryDay.date(from: day))
        return try #require(calendar.date(bySettingHour: hour, minute: minute, second: 0, of: noon))
    }

    static func noonOf(_ day: String) throws -> Date {
        try #require(EntryDay.date(from: day))
    }

    @Test func defaultTitleFormat() throws {
        #expect(EntryDay.defaultTitle(for: "2026-12-18", locale: Self.british) == "Friday, 18 Dec 2026")
        // The day of the month has no leading zero.
        #expect(EntryDay.defaultTitle(for: "2026-01-05", locale: Self.british) == "Monday, 5 Jan 2026")
        #expect(EntryDay.defaultTitle(for: "2013-05-01", locale: Self.british) == "Wednesday, 1 May 2013")
        // Not a day: no title.
        #expect(EntryDay.defaultTitle(for: "2026-02-31", locale: Self.british) == nil)
        #expect(EntryDay.defaultTitle(for: "nonsense", locale: Self.british) == nil)
        #expect(EntryDay.defaultTitle(for: "", locale: Self.british) == nil)
        // Another language gives its own names in the same order (not the language's own date format).
        let portuguese = try #require(EntryDay.defaultTitle(for: "2026-12-18", locale: Locale(identifier: "pt_BR")))
        #expect(portuguese.hasPrefix("sexta-feira, 18 "))
        #expect(portuguese.hasSuffix(" 2026"))
        // US English keeps the same order too, and a Buddhist-calendar language still gets the gregorian year.
        #expect(EntryDay.defaultTitle(for: "2026-12-18", locale: Locale(identifier: "en_US")) == "Friday, 18 Dec 2026")
        let thai = try #require(EntryDay.defaultTitle(for: "2026-12-18", locale: Locale(identifier: "th_TH")))
        #expect(thai.hasSuffix(" 2026"))
    }

    @Test func newEntryGetsDayTitle() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let evening = try Self.local("2026-12-18", 21)

        // "+": today's journal day.
        let draft = EditorDraft(repository: repository, entry: nil, now: evening, locale: Self.british)
        #expect(draft.title == "Friday, 18 Dec 2026")
        // A chosen day (a calendar tap, a reminder, Today's photos on another day).
        let chosen = EditorDraft(
            repository: repository, entry: nil, now: evening, day: "2026-01-05", locale: Self.british)
        #expect(chosen.title == "Monday, 5 Jan 2026")
        // Started at 00:40: the entry is about the day before, and so is its title.
        let night = try Self.local("2026-12-19", 0, 40)
        let late = EditorDraft(repository: repository, entry: nil, now: night, locale: Self.british)
        #expect(EntryDay.string(from: late.day) == "2026-12-18")
        #expect(late.title == "Friday, 18 Dec 2026")

        // The default title alone is nothing to keep: Cancel closes at once, Done is off, the background saves nothing.
        #expect(!draft.hasUnsavedChanges)
        #expect(draft.cancel() == .close)
        #expect(!draft.canFinish)
        #expect(!draft.hasChangesToKeep)
        await draft.appPhaseChanged(.background)
        #expect(await draft.finish() == .ignored)
        #expect(repository.entries.isEmpty)

        // With text it is a normal stored title.
        draft.text = "Cold and bright."
        #expect(draft.cancel() == .askToDiscard)
        #expect(await draft.finish() == .saved)
        #expect(repository.entries.map(\.title) == ["Friday, 18 Dec 2026"])
        // The user can change it or clear it.
        late.title = "Night walk"
        late.text = "Stars."
        #expect(await late.finish() == .saved)
        #expect(repository.entries.first { $0.body == "Stars." }?.title == "Night walk")
        chosen.title = "  "
        chosen.text = "No title."
        #expect(await chosen.finish() == .saved)
        let untitled = try #require(repository.entries.first { $0.body == "No title." })
        #expect(untitled.title == nil)

        // An entry that is opened keeps its own title: none here.
        let edit = EditorDraft(repository: repository, entry: untitled, now: evening, locale: Self.british)
        #expect(edit.title == "")
        #expect(!edit.hasUnsavedChanges)
    }

    @Test func dayChangeUpdatesDefaultTitle() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let evening = try Self.local("2026-12-18", 21)

        let draft = EditorDraft(repository: repository, entry: nil, now: evening, locale: Self.british)
        draft.pickDay(try Self.noonOf("2026-12-10"))
        #expect(draft.title == "Thursday, 10 Dec 2026")
        // Spaces around the default still count as the default.
        draft.title = "  Thursday, 10 Dec 2026 "
        draft.pickDay(try Self.noonOf("2026-01-05"))
        #expect(draft.title == "Monday, 5 Jan 2026")
        // A new entry whose title was cleared gets the new day's title.
        draft.title = ""
        draft.pickDay(try Self.noonOf("2026-12-17"))
        #expect(draft.title == "Thursday, 17 Dec 2026")
        // A future day becomes the latest day, and the title follows it.
        draft.pickDay(try Self.noonOf("2026-12-25"))
        #expect(EntryDay.string(from: draft.day) == "2026-12-18")
        #expect(draft.title == "Friday, 18 Dec 2026")
        draft.text = "Moved twice."
        #expect(await draft.finish() == .saved)

        // An opened entry whose title is still its day's default gets the new day's.
        let saved = try #require(repository.entries.first)
        let edit = EditorDraft(repository: repository, entry: saved, now: evening, locale: Self.british)
        edit.pickDay(try Self.noonOf("2026-12-12"))
        #expect(edit.title == "Saturday, 12 Dec 2026")
        #expect(await edit.finish() == .saved)
        let back = try #require(repository.entries.first { $0.id == saved.id })
        #expect(back.day == "2026-12-12" && back.title == "Saturday, 12 Dec 2026" && back.body == "Moved twice.")

        // An opened entry with no title stays without one.
        let plain = try await repository.save(
            Entry(id: UUID(), day: "2026-12-11", timeZone: "UTC", createdAt: evening, updatedAt: evening,
                  body: "Untitled"),
            original: nil)
        let editPlain = EditorDraft(repository: repository, entry: plain, now: evening, locale: Self.british)
        editPlain.pickDay(try Self.noonOf("2026-12-09"))
        #expect(editPlain.title == "")
        #expect(await editPlain.finish() == .saved)
        #expect(repository.entries.first { $0.id == plain.id }?.title == nil)
    }

    @Test func dayChangeKeepsTypedTitle() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let evening = try Self.local("2026-12-18", 21)

        let draft = EditorDraft(repository: repository, entry: nil, now: evening, locale: Self.british)
        draft.title = "Market day"
        draft.pickDay(try Self.noonOf("2026-12-10"))
        #expect(draft.title == "Market day")
        // A typed date of another day is a typed title too.
        draft.title = "Monday, 5 Jan 2026"
        draft.pickDay(try Self.noonOf("2026-12-11"))
        #expect(draft.title == "Monday, 5 Jan 2026")
        // The default title with more text is typed.
        draft.title = "Friday, 11 Dec 2026, rain"
        draft.pickDay(try Self.noonOf("2026-12-12"))
        #expect(draft.title == "Friday, 11 Dec 2026, rain")

        // An opened entry keeps its typed title.
        let entry = try await repository.save(
            Entry(id: UUID(), day: "2026-12-10", timeZone: "UTC", createdAt: evening, updatedAt: evening,
                  title: "Walk", body: "Before"),
            original: nil)
        let edit = EditorDraft(repository: repository, entry: entry, now: evening, locale: Self.british)
        edit.pickDay(try Self.noonOf("2026-12-01"))
        #expect(edit.title == "Walk")
        #expect(await edit.finish() == .saved)
        #expect(repository.entries.first { $0.id == entry.id }?.title == "Walk")
    }

    // MARK: Rich text

    /// A new entry starts with one empty bullet. The day's title and empty bullets are nothing to keep.
    @Test func newEntryStartsWithAnEmptyBullet() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let evening = try Self.local("2026-12-18", 21)

        let draft = EditorDraft(repository: repository, entry: nil, now: evening, locale: Self.british)
        #expect(draft.text == "- ")
        for empty in ["- ", "- \n- ", "- \n-  \n", "", "* "] {
            draft.text = empty
            #expect(!draft.hasUnsavedChanges, "\(empty.debugDescription)")
            #expect(draft.cancel() == .close)
            #expect(!draft.canFinish)
            #expect(!draft.hasChangesToKeep)
        }
        // A typed "• " or "– " is text.
        draft.text = "– "
        #expect(draft.canFinish)
        draft.text = "- "
        await draft.appPhaseChanged(.background)
        #expect(await draft.finish() == .ignored)
        #expect(repository.entries.isEmpty)

        // Topics: the list left open at the end is not saved.
        draft.text = "- Gym\n- Work\n- "
        #expect(draft.hasUnsavedChanges && draft.canFinish && draft.cancel() == .askToDiscard)
        #expect(await draft.finish() == .saved)
        #expect(repository.entries.map(\.body) == ["- Gym\n- Work"])
        #expect(!draft.hasUnsavedChanges)

        // A typed title alone is an entry, with an empty body.
        let titled = EditorDraft(repository: repository, entry: nil, now: evening, locale: Self.british)
        titled.title = "Rest day"
        #expect(titled.canFinish)
        #expect(await titled.finish() == .saved)
        #expect(repository.entries.first { $0.title == "Rest day" }?.body == "")
    }

    /// Opening and closing an entry without an edit never saves it: imported list markers and marks stay as they are.
    @Test func openedEntryIsNeverSavedWithoutAnEdit() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let evening = try Self.local("2026-12-18", 21)
        let body = "Grateful for:\n* figs\n+ the cheese man\n• rain\n– **Ana** *laughing*\n\\*not\\* _this_\n- "
        let imported = try await repository.save(
            Entry(
                id: UUID(), day: "2026-12-10", timeZone: "UTC", createdAt: evening, updatedAt: evening,
                title: "Market", body: body, source: "apple-journal:ABC"),
            original: nil)

        let draft = EditorDraft(repository: repository, entry: imported, now: evening, locale: Self.british)
        #expect(draft.text == body)
        #expect(!draft.hasUnsavedChanges)
        #expect(draft.cancel() == .close)
        #expect(!draft.hasChangesToKeep)
        await draft.appPhaseChanged(.background)
        #expect(await draft.finish() == .saved)
        #expect(repository.entries == [imported])

        // An edit writes "- " for every bullet; "• " and "– " lines are text and stay as they were.
        let edit = EditorDraft(repository: repository, entry: imported, now: evening, locale: Self.british)
        edit.text = RichMarkdown.markdown(from: RichMarkdown.lines(from: body)) + "Gym"
        #expect(await edit.finish() == .saved)
        #expect(
            repository.entries.map(\.body)
                == ["Grateful for:\n- figs\n- the cheese man\n• rain\n– **Ana** *laughing*\n\\*not\\* _this_\n- Gym"])
    }

    /// The default-title rule on opened entries.
    @Test func openedEntryWithOnlyItsDefaultTitleIsEmpty() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let evening = try Self.local("2026-12-18", 21)
        let place = Place(name: "Pinheiros market", latitude: -23.56, longitude: -46.69, source: .search)

        // Its default title, and everything else removed: Done is off, and Cancel asks first (it was not empty).
        let saved = try await repository.save(
            Entry(
                id: UUID(), day: "2026-12-18", timeZone: "UTC", createdAt: evening, updatedAt: evening,
                title: "Friday, 18 Dec 2026", body: "- Gym", media: [Self.immich(1)], places: [place]),
            original: nil)
        let edit = EditorDraft(repository: repository, entry: saved, now: evening, locale: Self.british)
        #expect(edit.canFinish && !edit.hasUnsavedChanges)
        edit.text = "- "
        edit.removeMedia(at: 0)
        edit.removePlace(place)
        #expect(!edit.canFinish)
        #expect(edit.hasUnsavedChanges)
        #expect(edit.cancel() == .askToDiscard)

        // A typed title and an empty body keep Done.
        let walk = try await repository.save(
            Entry(
                id: UUID(), day: "2026-12-10", timeZone: "UTC", createdAt: evening, updatedAt: evening,
                title: "Walk", body: "Before"),
            original: nil)
        let editWalk = EditorDraft(repository: repository, entry: walk, now: evening, locale: Self.british)
        editWalk.text = ""
        #expect(editWalk.canFinish)
        #expect(editWalk.hasUnsavedChanges)

        // A new entry with a typed title and no body: Done is on.
        let new = EditorDraft(repository: repository, entry: nil, now: evening, locale: Self.british)
        new.title = "Typed"
        new.text = ""
        #expect(new.canFinish)
    }

    // MARK: Templates

    /// The editor's Template menu works only while the entry is new and blank: a template replaces the starting text
    /// and nothing else (the title stays the day's), and its text alone is nothing to keep. Typed text, a typed title,
    /// a photo or an opened entry: no template.
    @Test func templateOnlyWhileBlank() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let evening = try Self.local("2026-12-18", 21)
        let topics = JournalTemplate.builtIns[0]
        let gratitude = JournalTemplate.builtIns[1]
        let morning = JournalTemplate.builtIns[2]

        let draft = EditorDraft(repository: repository, entry: nil, now: evening, locale: Self.british)
        #expect(draft.canApplyTemplate)
        draft.applyTemplate(gratitude)
        #expect(draft.text == gratitude.body)
        #expect(draft.title == "Friday, 18 Dec 2026")
        // The template's text alone is nothing to keep, and another template can replace it.
        #expect(!draft.hasUnsavedChanges && !draft.canFinish && !draft.hasChangesToKeep)
        #expect(draft.cancel() == .close)
        #expect(draft.isTextBlank)
        #expect(draft.canApplyTemplate)
        draft.applyTemplate(morning)
        #expect(draft.text == "")
        draft.applyTemplate(gratitude)
        #expect(draft.text == gratitude.body)
        // The rich editor gives the same text back for every built-in, so an untouched template stays blank.
        for template in JournalTemplate.builtIns {
            #expect(RichMarkdown.markdown(from: RichMarkdown.lines(from: template.body)) == template.body)
        }

        // Typed text: no template, and the menu's call changes nothing.
        let typed = "- Gym\n\n**Highlight**\n\n\n**Grateful for**\n- "
        draft.text = typed
        #expect(!draft.canApplyTemplate)
        #expect(!draft.isTextBlank)
        draft.applyTemplate(topics)
        #expect(draft.text == typed)
        #expect(draft.canFinish && draft.cancel() == .askToDiscard)
        // Back to the template's text: blank again.
        draft.text = gratitude.body
        #expect(draft.canApplyTemplate)
        // A typed title, a photo: not blank.
        draft.title = "Market"
        #expect(!draft.canApplyTemplate)
        draft.applyTemplate(morning)
        #expect(draft.text == gratitude.body)
        draft.title = "Friday, 18 Dec 2026"
        draft.add(media: [Self.immich(1)], places: [])
        #expect(!draft.canApplyTemplate)
        draft.removeMedia(at: 0)
        #expect(draft.canApplyTemplate)
        // Saved with typed text: the open list at the end goes, as for Topics.
        draft.text = "- Gym\n\n**Highlight**\n- Lunch\n\n**Grateful for**\n- "
        #expect(await draft.finish() == .saved)
        #expect(repository.entries.map(\.body) == ["- Gym\n\n**Highlight**\n- Lunch\n\n**Grateful for**"])

        // An opened entry: never, even emptied.
        let saved = try #require(repository.entries.first)
        let edit = EditorDraft(repository: repository, entry: saved, now: evening, locale: Self.british)
        #expect(!edit.canApplyTemplate)
        edit.text = "- "
        edit.title = ""
        #expect(!edit.canApplyTemplate)
        edit.applyTemplate(gratitude)
        #expect(edit.text == "- ")

        // A starting body (the default template) is blank too.
        let started = EditorDraft(
            repository: repository, entry: nil, now: evening, locale: Self.british, body: "**Wins**\n- ")
        #expect(started.text == "**Wins**\n- ")
        #expect(started.title == "Friday, 18 Dec 2026")
        #expect(started.canApplyTemplate && !started.canFinish && !started.hasChangesToKeep)
        // A starting title (the weekly review's) is like the day's default: with the starting body alone, nothing to
        // keep until the user changes something. Its body is its own: no Template menu.
        let titled = EditorDraft(
            repository: repository, entry: nil, now: evening, locale: Self.british, body: "- Facts\n- ",
            title: "Week in review")
        #expect(titled.title == "Week in review")
        #expect(titled.text == "- Facts\n- ")
        #expect(!titled.canApplyTemplate)
        #expect(!titled.canFinish && !titled.hasChangesToKeep && !titled.hasUnsavedChanges)
        #expect(titled.cancel() == .close)
        titled.title = "My week"
        #expect(titled.canFinish && titled.hasChangesToKeep && titled.cancel() == .askToDiscard)
        titled.title = "Week in review"
        #expect(!titled.canFinish && !titled.canApplyTemplate)
        titled.text = "- Facts\n- Snow"
        #expect(titled.canFinish && titled.hasChangesToKeep)
        // An opened entry ignores a starting body and title.
        let opened = EditorDraft(
            repository: repository, entry: saved, now: evening, locale: Self.british, body: "x", title: "y")
        #expect(opened.text == saved.body && opened.title == (saved.title ?? ""))
    }

    /// A new entry saved with a template's text untouched (only a photo, a place or a mood added) stores no text: the
    /// template's headings are not the user's words. Typed text stores the whole text. The weekly review's body is its
    /// own text and is stored.
    @Test func untouchedTemplateIsStoredEmpty() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let evening = try Self.local("2026-12-18", 21)
        let gratitude = JournalTemplate.builtIns[1]
        let place = Place(name: "Pinheiros market", latitude: -23.56, longitude: -46.69, source: .search)

        // The default template and a photo.
        let photo = EditorDraft(
            repository: repository, entry: nil, now: evening, locale: Self.british, body: gratitude.body)
        photo.add(media: [Self.immich(1)], places: [])
        #expect(await photo.finish() == .saved)
        #expect(repository.entries.first { $0.id == photo.entryID }?.body == "")
        #expect(!photo.hasUnsavedChanges)
        // Typed text afterwards: the whole text, without the open list at its end.
        photo.text = gratitude.body.replacingOccurrences(of: "**Highlight**\n", with: "**Highlight**\nSnow")
        #expect(photo.hasUnsavedChanges)
        #expect(await photo.finish() == .saved)
        #expect(
            repository.entries.first { $0.id == photo.entryID }?.body == "- \n\n**Highlight**\nSnow\n\n**Grateful for**")

        // A template from the menu and a place.
        let placed = EditorDraft(repository: repository, entry: nil, now: evening, locale: Self.british)
        placed.applyTemplate(gratitude)
        placed.addPlace(place)
        #expect(await placed.finish() == .saved)
        #expect(repository.entries.first { $0.id == placed.entryID }?.body == "")

        // A template and a mood.
        let mood = EditorDraft(
            repository: repository, entry: nil, now: evening, locale: Self.british, body: "**Wins**\n- ")
        mood.setMood(MoodCheckIn(valence: .pleasant, labels: [.happy], associations: [.friends]))
        #expect(await mood.finish() == .saved)
        #expect(repository.entries.first { $0.id == mood.entryID }?.body == "")

        // The weekly review (a starting title): its body stays, without the open list at its end.
        let review = EditorDraft(
            repository: repository, entry: nil, now: evening, locale: Self.british,
            body: "- Days written: 2 of 7\n\n**Best moment**\n- ", title: "Week in review")
        review.add(media: [Self.immich(2)], places: [])
        #expect(await review.finish() == .saved)
        #expect(
            repository.entries.first { $0.id == review.entryID }?.body == "- Days written: 2 of 7\n\n**Best moment**")
    }

    /// The weekly review's starting title with spaces around it is still untouched: nothing to keep.
    @Test func startingTitleIgnoresSpaces() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let evening = try Self.local("2026-12-18", 21)
        let review = EditorDraft(
            repository: repository, entry: nil, now: evening, locale: Self.british, body: "- Facts\n- ",
            title: "Week in review")
        for spaced in ["Week in review ", " Week in review", "Week in review\n"] {
            review.title = spaced
            #expect(!review.canFinish, "\(spaced.debugDescription)")
            #expect(!review.hasChangesToKeep && !review.hasUnsavedChanges)
            #expect(review.cancel() == .close)
        }
        review.title = "Week in review, cold"
        #expect(review.canFinish && review.cancel() == .askToDiscard)
    }
}
