import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The full editor's draft: media kept in order by link, photos from the photo picker, places, and the journal day.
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

    @Test func mediaAddRemoveAndOrderByLink() async throws {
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
        draft.moveMedia(a.link, to: c.link)
        #expect(draft.media == [b, c, a])
        draft.moveMedia(a.link, to: b.link)
        #expect(draft.media == [a, b, c])
        // One step left or right; nothing past the ends.
        draft.moveMedia(c.link, by: -1)
        #expect(draft.media == [a, c, b])
        #expect(!draft.canMoveMedia(a.link, by: -1))
        #expect(!draft.canMoveMedia(b.link, by: 1))
        draft.moveMedia(b.link, by: 1)
        draft.moveMedia(a.link, by: -1)
        #expect(draft.media == [a, c, b])
        // Two items with the same type and position keep apart: they are found by their link.
        let twin = Self.immich(4)
        draft.add(media: [twin, a], places: [])
        #expect(draft.media == [a, c, b, twin])
        draft.removeMedia(a.link)
        #expect(draft.media == [c, b, twin])
        // An unknown link changes nothing.
        draft.removeMedia(Self.immich(9).link)
        draft.moveMedia(Self.immich(9).link, to: c.link)
        #expect(draft.media == [c, b, twin])

        // A drag carries a token that means nothing outside the editor: no asset id, no photo identifier.
        let token = draft.dragToken(for: b.link)
        #expect(token == draft.dragToken(for: b.link))
        #expect(!token.contains("B/L0/001") && !token.contains("6f1c2a50"))
        #expect(draft.link(forDragToken: token) == b.link)
        #expect(draft.link(forDragToken: "B/L0/001") == nil)

        // The order is what is saved.
        #expect(await draft.finish() == .saved)
        #expect(repository.entries.first?.media == [c, b, twin])
        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries.first?.media == [c, b, twin])
        // A photo-only entry has no text and is valid.
        #expect(reopened.entries.first?.body == "")
        #expect(reopened.entries.first?.title == nil)

        // Removing all photos of a photo-only entry leaves nothing to save: Done is off.
        let saved = try #require(repository.entries.first)
        let edit = EditorDraft(repository: repository, entry: saved)
        for ref in edit.media { edit.removeMedia(ref.link) }
        #expect(edit.hasUnsavedChanges)
        #expect(!edit.canFinish)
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

    @Test func textStyleInTheDraft() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let draft = EditorDraft(repository: repository, entry: nil)
        draft.text = "Grateful for:\nfigs\nthe cheese man"
        // "figs" selected: bold, and the selection stays on the word.
        let figs = try #require(draft.text.range(of: "figs"))
        let selected = draft.toggle(.bold, selection: figs)
        #expect(draft.text == "Grateful for:\n**figs**\nthe cheese man")
        #expect(draft.text[selected] == "figs")
        #expect(draft.isActive(.bold, selection: selected))
        #expect(!draft.isActive(.italic, selection: selected))
        // List on the two lines.
        let lines = try #require(draft.text.range(of: "**figs**\nthe cheese man"))
        _ = draft.toggle(.list, selection: lines)
        #expect(draft.text == "Grateful for:\n- **figs**\n- the cheese man")
        // No selection: the end of the text.
        _ = draft.toggle(.italic, selection: nil)
        #expect(draft.text == "Grateful for:\n- **figs**\n- the cheese *man*")
        // A stale selection past the end is safe.
        let stale = draft.text.endIndex..<draft.text.endIndex
        draft.text = "short"
        _ = draft.toggle(.bold, selection: stale)
        #expect(draft.text == "**short**")
        #expect(await draft.finish() == .saved)
        #expect(repository.entries.first?.body == "**short**")
    }
}
