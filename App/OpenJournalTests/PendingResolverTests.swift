import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

@MainActor
struct PendingResolverTests {
    /// 2026-12-16T10:54:22Z.
    static let noon = LibraryPhotosTests.noon

    static func photo(
        _ id: String, sha1: String, at date: Date = noon, width: Int = 4032, height: Int = 3024
    ) -> PendingPhoto {
        PendingPhoto(localIdentifier: id, sha1Base64: sha1, capturedAt: date, pixelWidth: width, pixelHeight: height)
    }

    static func entry(_ body: String, media: [MediaRef], zone: String = "UTC") -> Entry {
        Entry(
            id: UUID(), day: "2026-12-16", timeZone: zone, createdAt: noon, updatedAt: noon, body: body, media: media)
    }

    private func resolver(_ search: FakeImmichSearch, library: LibraryPhotos? = nil) -> PendingResolver {
        PendingResolver(search: search, library: library, timeZone: .gmt)
    }

    @Test func pendingResolvedWhenImmichHasIt() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        let sameFile = Self.photo("SAME/L0/001", sha1: ImmichFixtures.checksum(1))
        // Immich has a converted copy: another checksum, the same second, the same size (turned).
        let converted = Self.photo("CONVERTED/L0/001", sha1: ImmichFixtures.checksum(2), at: Self.noon.addingTimeInterval(60))
        let linked = UUID().uuidString.lowercased()
        let sameId = UUID().uuidString.lowercased()
        let convertedId = UUID().uuidString.lowercased()
        let search = FakeImmichSearch(assets: [
            ImmichFixtures.asset(id: sameId, checksum: sameFile.sha1Base64, takenAt: Self.noon),
            ImmichFixtures.asset(
                id: convertedId, checksum: ImmichFixtures.checksum(9), takenAt: Self.noon.addingTimeInterval(60.6),
                width: 3024, height: 4032),
        ])
        let entry = try await repository.save(
            Self.entry(
                "Lunch",
                media: [
                    MediaRef(link: .immich(assetId: linked), type: .photo),
                    MediaRef(link: .pending(sameFile), type: .livePhoto, caption: "Ana"),
                    MediaRef(link: .pending(converted), type: .photo),
                ]),
            original: nil)
        let other = try await repository.save(Self.entry("No photos", media: []), original: nil)
        _ = await repository.sync()
        #expect(repository.unsyncedIDs.isEmpty)
        // This iPhone sees the whole library and still has the converted photo, with no twin: the time match holds.
        let library = LibraryPhotos(
            library: FakePhotoLibrary(items: [
                .init(asset: LibraryPhotosTests.asset("CONVERTED/L0/001", at: converted.capturedAt), original: nil)
            ]),
            cacheFile: journal.folder.url.appendingPathComponent("checksums.json"))

        let report = await resolver(search, library: library).resolve(in: repository)

        #expect(report == .init(pending: 2, resolved: 2, saved: 1, copies: 0, immichOffline: false))
        let shown = try #require(repository.entries.first { $0.id == entry.id })
        #expect(shown.media == [
            MediaRef(link: .immich(assetId: linked), type: .photo),
            MediaRef(link: .immich(assetId: sameId), type: .livePhoto, caption: "Ana"),
            MediaRef(link: .immich(assetId: convertedId), type: .photo),
        ])
        #expect(shown.body == "Lunch")
        #expect(repository.entries.count == 2)
        // Only the changed entry is a new local edit; it syncs like any other.
        #expect(repository.unsyncedIDs == [entry.id])
        #expect(repository.entries.first { $0.id == other.id } == other)
        // One checksum search for both, then the photo's day for the one without a file match.
        #expect(search.checksumCalls == [[sameFile.sha1Base64, converted.sha1Base64].sorted()])
        #expect(search.dayCalls == ["2026-12-16"])
        // What is stored: a new repository on the store reads the same.
        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries.first { $0.id == entry.id }?.media == shown.media)

        // Nothing pending any more: the next run asks Immich nothing.
        let again = await resolver(search).resolve(in: repository)
        #expect(again == .init())
        #expect(search.checksumCalls.count == 1)
    }

    @Test func resolverUsesOriginalAndKeepsEdits() async throws {
        let api = InMemoryJournalAPI()
        let key = JournalKey.generate()
        let phone = try TestJournal(api: api, key: key)
        let ipad = try TestJournal(api: api, key: key)
        defer {
            phone.cleanUp()
            ipad.cleanUp()
        }
        let first = Self.photo("FIRST/L0/001", sha1: ImmichFixtures.checksum(1))
        let second = Self.photo("SECOND/L0/001", sha1: ImmichFixtures.checksum(2))
        let firstId = UUID().uuidString.lowercased()
        let secondId = UUID().uuidString.lowercased()
        let assets = [
            ImmichFixtures.asset(id: firstId, checksum: first.sha1Base64, takenAt: Self.noon),
            ImmichFixtures.asset(id: secondId, checksum: second.sha1Base64, takenAt: Self.noon),
        ]

        // 1. An edit saved while Immich is asked: the link changes on top of it (the entry as shown then).
        let lunch = try await phone.repository.save(
            Self.entry("Lunch", media: [MediaRef(link: .pending(first), type: .photo)]), original: nil)
        let whileAsking = FakeImmichSearch(assets: assets) {
            let shown = phone.repository.entries.first { $0.id == lunch.id }!
            var edited = shown
            edited.body = "Lunch with Ana"
            _ = try? await phone.repository.save(edited, original: shown)
        }
        let report = await resolver(whileAsking).resolve(in: phone.repository)
        #expect(report.resolved == 1 && report.copies == 0)
        #expect(phone.repository.entries.count == 1)
        let resolved = try #require(phone.repository.entries.first)
        #expect(resolved.id == lunch.id)
        #expect(resolved.body == "Lunch with Ana")
        #expect(resolved.media == [MediaRef(link: .immich(assetId: firstId), type: .photo)])

        // 2. An edit from the iPad reaches the store while Immich is asked, before the list shows it: the resolver's
        // original is stale. Its save becomes a copy; the iPad's text stays in the entry. Nothing is lost.
        let walk = try await phone.repository.save(
            Self.entry("Walk", media: [MediaRef(link: .pending(second), type: .photo)]), original: nil)
        _ = await phone.repository.sync()
        _ = await ipad.repository.sync()
        let onIPad = try #require(ipad.repository.entries.first { $0.id == walk.id })
        var fromIPad = onIPad
        fromIPad.body = "Walk by the river"
        _ = try await ipad.repository.save(fromIPad, original: onIPad)
        _ = await ipad.repository.sync()

        let pulling = FakeImmichSearch(assets: assets) {
            // The sync engine stores the pulled edit; the repository has not loaded it yet.
            _ = try? await phone.engine.sync(key: key)
        }
        let stale = await resolver(pulling).resolve(in: phone.repository)
        #expect(stale.resolved == 1 && stale.saved == 1 && stale.copies == 1)
        try await phone.repository.load()
        let kept = try #require(phone.repository.entries.first { $0.id == walk.id })
        #expect(kept.body == "Walk by the river")
        #expect(kept.media == [MediaRef(link: .pending(second), type: .photo)])
        let copy = try #require(phone.repository.entries.first { $0.conflictOf == walk.id })
        #expect(copy.body == "Walk")
        #expect(copy.media == [MediaRef(link: .immich(assetId: secondId), type: .photo)])

        // The next run links the entry itself, with the iPad's text.
        let next = await resolver(FakeImmichSearch(assets: assets)).resolve(in: phone.repository)
        #expect(next.resolved == 1 && next.copies == 0)
        let done = try #require(phone.repository.entries.first { $0.id == walk.id })
        #expect(done.body == "Walk by the river")
        #expect(done.media == [MediaRef(link: .immich(assetId: secondId), type: .photo)])
    }

    @Test func noMatchKeepsPending() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        let t = Self.noon
        // Each photo has no file match; each case fails one rule of the time match.
        let late = Self.photo("LATE", sha1: ImmichFixtures.checksum(1), at: t)  // Immich: 1.5 s later
        let resized = Self.photo("RESIZED", sha1: ImmichFixtures.checksum(2), at: t.addingTimeInterval(100))
        let twice = Self.photo("TWICE", sha1: ImmichFixtures.checksum(3), at: t.addingTimeInterval(200))
        let sizeless = Self.photo("SIZELESS", sha1: ImmichFixtures.checksum(4), at: t.addingTimeInterval(300))
        let video = Self.photo("VIDEO", sha1: ImmichFixtures.checksum(5), at: t.addingTimeInterval(400))
        let burst = Self.photo("BURST", sha1: ImmichFixtures.checksum(6), at: t.addingTimeInterval(500))
        // Its only time candidate is the file of another pending photo.
        let neighbour = Self.photo("NEIGHBOUR", sha1: ImmichFixtures.checksum(7), at: t.addingTimeInterval(600))
        let taken = Self.photo("TAKEN", sha1: ImmichFixtures.checksum(8), at: t.addingTimeInterval(600.5))
        let malformed = Self.photo("MALFORMED", sha1: "not a checksum", at: t.addingTimeInterval(700))
        let immich = [
            ImmichFixtures.asset(checksum: ImmichFixtures.checksum(11), takenAt: t.addingTimeInterval(1.5)),
            ImmichFixtures.asset(
                checksum: ImmichFixtures.checksum(12), takenAt: t.addingTimeInterval(100), width: 4000, height: 3000),
            ImmichFixtures.asset(checksum: ImmichFixtures.checksum(13), takenAt: t.addingTimeInterval(200.2)),
            ImmichFixtures.asset(checksum: ImmichFixtures.checksum(14), takenAt: t.addingTimeInterval(199.5)),
            ImmichFixtures.asset(
                checksum: ImmichFixtures.checksum(15), takenAt: t.addingTimeInterval(300), width: nil, height: nil),
            ImmichFixtures.asset(type: .image, checksum: ImmichFixtures.checksum(16), takenAt: t.addingTimeInterval(400)),
            ImmichFixtures.asset(checksum: ImmichFixtures.checksum(17), takenAt: t.addingTimeInterval(500)),
            ImmichFixtures.asset(checksum: taken.sha1Base64, takenAt: t.addingTimeInterval(600.5)),
            ImmichFixtures.asset(id: "not-a-uuid", checksum: ImmichFixtures.checksum(18), takenAt: t.addingTimeInterval(700)),
        ]
        let library = LibraryPhotos(
            library: FakePhotoLibrary(items: [
                .init(asset: LibraryPhotosTests.asset("BURST", at: burst.capturedAt), original: nil),
                .init(asset: LibraryPhotosTests.asset("BURST-2", at: burst.capturedAt.addingTimeInterval(0.4)), original: nil),
            ]),
            cacheFile: journal.folder.url.appendingPathComponent("checksums.json"))
        let pendingRefs = [late, resized, twice, sizeless, burst, neighbour, malformed].map {
            MediaRef(link: .pending($0), type: .photo)
        } + [MediaRef(link: .pending(video), type: .video)]
        let entry = try await repository.save(Self.entry("Day", media: pendingRefs), original: nil)
        let takenEntry = try await repository.save(
            Self.entry("Taken", media: [MediaRef(link: .pending(taken), type: .photo)]), original: nil)
        _ = await repository.sync()

        // Immich offline: nothing changes, no day search, nothing saved.
        let offline = FakeImmichSearch(assets: immich, failure: .notConnectedToInternet)
        let down = await resolver(offline, library: library).resolve(in: repository)
        #expect(down == .init(pending: 9, resolved: 0, saved: 0, copies: 0, immichOffline: true))
        #expect(offline.dayCalls.isEmpty)
        #expect(repository.unsyncedIDs.isEmpty)
        #expect(repository.entries.first { $0.id == entry.id } == entry)

        // Immich answers: only TAKEN (same file) is linked. The others stay pending, in their place.
        let search = FakeImmichSearch(assets: immich)
        let report = await resolver(search, library: library).resolve(in: repository)
        #expect(report == .init(pending: 9, resolved: 1, saved: 1, copies: 0, immichOffline: false))
        #expect(repository.entries.first { $0.id == entry.id } == entry)
        #expect(repository.unsyncedIDs == [takenEntry.id])
        // The malformed checksum is never sent.
        #expect(search.checksumCalls.count == 1)
        #expect(!(search.checksumCalls.first ?? []).contains("not a checksum"))

        // Without the burst twin on this iPhone, BURST links by time and size. NEIGHBOUR still does not: TAKEN, now
        // linked, is a second such photo on this iPhone.
        let alone = LibraryPhotos(
            library: FakePhotoLibrary(items: [
                .init(asset: LibraryPhotosTests.asset("BURST", at: burst.capturedAt), original: nil),
                .init(asset: LibraryPhotosTests.asset("NEIGHBOUR", at: neighbour.capturedAt), original: nil),
                .init(asset: LibraryPhotosTests.asset("TAKEN", at: taken.capturedAt), original: nil),
            ]),
            cacheFile: journal.folder.url.appendingPathComponent("checksums-2.json"))
        let linked = await resolver(FakeImmichSearch(assets: immich), library: alone).resolve(in: repository)
        #expect(linked.resolved == 1)
        let media = try #require(repository.entries.first { $0.id == entry.id }?.media)
        #expect(media.filter { !$0.link.isPending }.count == 1)
        #expect(media[4].link == .immich(assetId: immich[6].id))
        #expect(media.count == pendingRefs.count)
    }

    @Test func unreadableRevisionIsSkipped() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        let first = Self.photo("FIRST/L0/001", sha1: ImmichFixtures.checksum(1))
        let second = Self.photo("SECOND/L0/001", sha1: ImmichFixtures.checksum(2))
        let firstId = UUID().uuidString.lowercased()
        let secondId = UUID().uuidString.lowercased()
        let assets = [
            ImmichFixtures.asset(id: firstId, checksum: first.sha1Base64, takenAt: Self.noon),
            ImmichFixtures.asset(id: secondId, checksum: second.sha1Base64, takenAt: Self.noon),
        ]
        let entry = try await repository.save(
            Self.entry("Lunch", media: [MediaRef(link: .pending(first), type: .photo)]), original: nil)
        _ = await repository.sync()
        // The server holds a revision of it that this app cannot read (a newer app version, another key).
        try await journal.store.markUnreadable(id: entry.id, serverRevision: 2)

        // Run after run: no copy, no save, the entry as it was, and Immich is not asked for it.
        let search = FakeImmichSearch(assets: assets)
        for _ in 0..<2 {
            let report = await resolver(search).resolve(in: repository)
            #expect(report == .init(pending: 1, resolved: 0, saved: 0, copies: 0, immichOffline: false, skipped: 1))
            #expect(repository.entries == [entry])
            #expect(repository.unsyncedIDs.isEmpty)
        }
        #expect(search.checksumCalls.isEmpty)
        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries == [entry])

        // Marked while the resolver waits for Immich: skipped at the save too.
        try await journal.store.clearUnreadable(id: entry.id)
        let walk = try await repository.save(
            Self.entry("Walk", media: [MediaRef(link: .pending(second), type: .photo)]), original: nil)
        _ = await repository.sync()
        let marking = FakeImmichSearch(assets: assets) {
            try? await journal.store.markUnreadable(id: entry.id, serverRevision: 2)
            try? await journal.store.markUnreadable(id: walk.id, serverRevision: 2)
        }
        let raced = await resolver(marking).resolve(in: repository)
        #expect(raced.saved == 0 && raced.copies == 0 && raced.skipped == 2)
        #expect(repository.entries.count == 2)
        #expect(repository.unsyncedIDs.isEmpty)

        // Readable again: linked as usual, in place.
        try await journal.store.clearUnreadable(id: entry.id)
        try await journal.store.clearUnreadable(id: walk.id)
        let report = await resolver(FakeImmichSearch(assets: assets)).resolve(in: repository)
        #expect(report == .init(pending: 2, resolved: 2, saved: 2, copies: 0, immichOffline: false, skipped: 0))
        #expect(repository.entries.count == 2)
        #expect(repository.entries.first { $0.id == entry.id }?.media == [
            MediaRef(link: .immich(assetId: firstId), type: .photo)
        ])
        #expect(repository.entries.first { $0.id == walk.id }?.media == [
            MediaRef(link: .immich(assetId: secondId), type: .photo)
        ])
    }

    @Test func timeMatchNeedsTheWholeLibraryAndThePhoto() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        // Edited on this iPhone after it was added: Immich has a file with another checksum, at the same second.
        let photo = Self.photo("EDITED/L0/001", sha1: ImmichFixtures.checksum(1))
        let assetId = UUID().uuidString.lowercased()
        let search = FakeImmichSearch(assets: [
            ImmichFixtures.asset(id: assetId, checksum: ImmichFixtures.checksum(9), takenAt: Self.noon)
        ])
        let entry = try await repository.save(
            Self.entry("Edited", media: [MediaRef(link: .pending(photo), type: .photo)]), original: nil)
        let here = LibraryPhotosTests.asset("EDITED/L0/001")
        func library(_ access: LibraryAccess, _ assets: [LibraryAsset]) -> LibraryPhotos {
            LibraryPhotos(
                library: FakePhotoLibrary(access: access, items: assets.map { .init(asset: $0, original: nil) }),
                cacheFile: journal.folder.url.appendingPathComponent("checksums-\(UUID().uuidString).json"))
        }

        // Limited access (a burst twin may be outside the selection), no access, no library: it stays pending, and
        // Immich's day is not searched.
        for access in [LibraryAccess.limited, .denied] {
            let report = await resolver(search, library: library(access, [here])).resolve(in: repository)
            #expect(report == .init(pending: 1))
        }
        #expect(await resolver(search).resolve(in: repository) == .init(pending: 1))
        #expect(search.dayCalls.isEmpty)
        // The whole library, but the photo is not on this iPhone (deleted, or a link made on another device): pending.
        let gone = await resolver(search, library: library(.full, [])).resolve(in: repository)
        #expect(gone == .init(pending: 1))
        // Only a burst twin is here (the linked photo is gone): pending.
        let twin = LibraryPhotosTests.asset("TWIN/L0/001", at: Self.noon.addingTimeInterval(0.3))
        let twinOnly = await resolver(search, library: library(.full, [twin])).resolve(in: repository)
        #expect(twinOnly == .init(pending: 1))
        // The photo and its twin: pending.
        let both = await resolver(search, library: library(.full, [here, twin])).resolve(in: repository)
        #expect(both == .init(pending: 1))
        #expect(repository.entries == [entry])
        #expect(repository.unsyncedIDs == [entry.id])

        // The whole library, the photo here, no twin: linked.
        let confirmed = await resolver(search, library: library(.full, [here])).resolve(in: repository)
        #expect(confirmed == .init(pending: 1, resolved: 1, saved: 1))
        #expect(repository.entries.first?.media == [MediaRef(link: .immich(assetId: assetId), type: .photo)])
    }

    @Test func photoAlreadyInTheEntryStaysPending() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        let photo = Self.photo("TWICE/L0/001", sha1: ImmichFixtures.checksum(1))
        // The same file twice in the library (a duplicate), picked both times.
        let duplicate = Self.photo("TWICE/L0/002", sha1: ImmichFixtures.checksum(1), at: Self.noon.addingTimeInterval(9))
        let other = Self.photo("OTHER/L0/001", sha1: ImmichFixtures.checksum(2))
        let assetId = UUID().uuidString.lowercased()
        let otherId = UUID().uuidString.lowercased()
        let search = FakeImmichSearch(assets: [
            ImmichFixtures.asset(id: assetId, checksum: photo.sha1Base64, takenAt: Self.noon),
            ImmichFixtures.asset(id: otherId, checksum: other.sha1Base64, takenAt: Self.noon),
        ])
        // Added from Immich, then again from this iPhone while Immich was offline.
        let again = try await repository.save(
            Self.entry(
                "Again",
                media: [
                    MediaRef(link: .immich(assetId: assetId), type: .photo),
                    MediaRef(link: .pending(photo), type: .photo),
                    MediaRef(link: .pending(other), type: .photo),
                ]),
            original: nil)
        let twice = try await repository.save(
            Self.entry(
                "Twice",
                media: [MediaRef(link: .pending(photo), type: .photo), MediaRef(link: .pending(duplicate), type: .photo)]),
            original: nil)

        let report = await resolver(search).resolve(in: repository)

        // Each entry links each Immich asset once; the second link to it stays pending, in its place.
        #expect(report == .init(pending: 4, resolved: 2, saved: 2, alreadyInEntry: 2))
        #expect(repository.entries.first { $0.id == again.id }?.media == [
            MediaRef(link: .immich(assetId: assetId), type: .photo),
            MediaRef(link: .pending(photo), type: .photo),
            MediaRef(link: .immich(assetId: otherId), type: .photo),
        ])
        #expect(repository.entries.first { $0.id == twice.id }?.media == [
            MediaRef(link: .immich(assetId: assetId), type: .photo),
            MediaRef(link: .pending(duplicate), type: .photo),
        ])
        // The next run changes nothing.
        let next = await resolver(search).resolve(in: repository)
        #expect(next == .init(pending: 2, alreadyInEntry: 2))
    }

    @Test func timeMatchNeedsTimeAndSize() {
        let t = Self.noon
        let asset = ImmichFixtures.asset(checksum: ImmichFixtures.checksum(1), takenAt: t)
        func match(_ offset: TimeInterval, _ width: Int = 4032, _ height: Int = 3024, _ type: MediaType = .photo)
            -> Int
        {
            ImmichMatch.candidates(
                capturedAt: t.addingTimeInterval(offset), width: width, height: height, type: type, in: [asset]
            ).count
        }
        #expect(match(0) == 1)
        #expect(match(1) == 1)
        #expect(match(-1) == 1)
        #expect(match(1.01) == 0)
        #expect(match(0, 3024, 4032) == 1)
        #expect(match(0, 4032, 3023) == 0)
        #expect(match(0, 4032, 3024, .livePhoto) == 1)
        #expect(match(0, 4032, 3024, .video) == 0)
        #expect(match(0, 0, 0) == 0)
        #expect(PendingResolver.day(of: t, in: .gmt) == "2026-12-16")
        #expect(PendingResolver.day(of: t, in: TimeZone(identifier: "Pacific/Kiritimati")!) == "2026-12-17")
    }

    @Test func lockStopsTheResolver() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let photo = Self.photo("LOCKED", sha1: ImmichFixtures.checksum(1))
        let entry = try await journal.repository.save(
            Self.entry("Locked", media: [MediaRef(link: .pending(photo), type: .photo)]), original: nil)
        let search = FakeImmichSearch(assets: [
            ImmichFixtures.asset(checksum: photo.sha1Base64, takenAt: Self.noon)
        ]) {
            // The iPhone locks while Immich is asked.
            journal.repository.close()
        }
        let report = await resolver(search).resolve(in: journal.repository)
        #expect(report.saved == 0)
        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries == [entry])
    }

    @Test func entryOpenInTheEditorIsLeftAlone() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        let photo = Self.photo("OPEN/L0/001", sha1: ImmichFixtures.checksum(3))
        let assetId = UUID().uuidString.lowercased()
        let opened = Flag(false)
        let search = FakeImmichSearch(
            assets: [ImmichFixtures.asset(id: assetId, checksum: photo.sha1Base64, takenAt: Self.noon)],
            duringChecksumSearch: { opened.value = true })
        let entry = try await repository.save(
            Self.entry("Walk", media: [MediaRef(link: .pending(photo), type: .photo)]), original: nil)
        let draft = EditorDraft(repository: repository, entry: entry)
        let open = Flag(true)
        let resolver = PendingResolver(
            search: search, library: nil, timeZone: .gmt, isOpen: { open.value && draft.editingIDs.contains($0) })

        // Open in the editor, with an edit not saved yet: no change, and Immich is not asked.
        draft.text = "Walk in the park"
        let skipped = await resolver.resolve(in: repository)
        #expect(skipped == .init(pending: 1, open: 1))
        #expect(search.checksumCalls.isEmpty)
        #expect(repository.entries == [entry])
        // So the editor's save is not a copy.
        #expect(await draft.finish() == .saved)
        #expect(repository.entries.count == 1)
        #expect(repository.entries.first?.conflictOf == nil)
        #expect(repository.entries.first?.body == "Walk in the park")

        // Opened while Immich is asked: checked again right before the save.
        open.value = false
        let lateOpen = PendingResolver(
            search: search, library: nil, timeZone: .gmt,
            isOpen: { opened.value && draft.editingIDs.contains($0) })
        let late = await lateOpen.resolve(in: repository)
        #expect(late.open == 1)
        #expect(late.saved == 0)
        #expect(repository.entries.first?.media == entry.media)

        // After the editor closes: linked in place, the edit kept, no copy.
        opened.value = false
        let linked = await resolver.resolve(in: repository)
        #expect(linked == .init(pending: 1, resolved: 1, saved: 1, copies: 0))
        #expect(repository.entries.count == 1)
        #expect(repository.entries.first?.media == [MediaRef(link: .immich(assetId: assetId), type: .photo)])
        #expect(repository.entries.first?.body == "Walk in the park")
    }
}
