import CryptoKit
import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

@MainActor
struct TodayPhotosModelTests {
    /// A local time on `day` ("yyyy-MM-dd") in this iPhone's zone.
    static func local(_ day: String, _ hour: Int, _ minute: Int = 0) -> Date {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(
            from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: hour, minute: minute))!
    }

    static func libraryAsset(
        _ id: String, at date: Date, type: MediaType = .photo, point: GeoPoint? = nil
    ) -> LibraryAsset {
        LibraryAsset(
            localIdentifier: id, type: type, capturedAt: date, modifiedAt: nil, pixelWidth: 4032, pixelHeight: 3024,
            duration: type == .video ? 75 : 0, location: point)
    }

    static func sha1(_ text: String) -> String {
        Data(Insecure.SHA1.hash(data: Data(text.utf8))).base64EncodedString()
    }

    static func immich(
        _ id: String, at date: Date, type: ImmichAssetType = .image, point: GeoPoint? = nil, durationMs: Int? = nil,
        live: Bool = false
    ) -> ImmichAsset {
        ImmichFixtures.asset(
            id: id, type: type, checksum: ImmichFixtures.checksum(UInt8.random(in: 20...250)), takenAt: date,
            zone: .current, point: point, durationMs: durationMs,
            livePhotoVideoId: live ? UUID().uuidString.lowercased() : nil)
    }

    static let market = GeoPoint(latitude: -23.5617, longitude: -46.6917)
    static let square = GeoPoint(latitude: -23.5573, longitude: -46.6834)
    static let beach = GeoPoint(latitude: -23.9900, longitude: -46.2600)

    struct Rig {
        let folder = TemporaryFolder()
        let library: FakePhotoLibrary
        let photos: LibraryPhotos
        let search: FakeImmichSearch?
        let naming: FakePlaceNaming
        let names: PlaceNames

        init(
            library: FakePhotoLibrary, immich: [ImmichAsset]? = [], failure: URLError.Code? = nil,
            places: [(point: GeoPoint, name: String)] = []
        ) {
            self.library = library
            photos = LibraryPhotos(library: library, cacheFile: folder.url.appendingPathComponent("sums.json"))
            search = immich.map { FakeImmichSearch(assets: $0, failure: failure) }
            naming = FakePlaceNaming(places)
            names = PlaceNames(naming: naming)
        }

        @MainActor func model(
            day: String? = nil, purpose: TodayPhotosModel.Purpose = .newEntry, now: Date
        ) -> TodayPhotosModel {
            TodayPhotosModel(
                day: day, purpose: purpose, library: photos, immich: search, placeNames: names, now: now,
                timeZone: .current)
        }
    }

    // MARK: Days

    @Test func opensOnTheJournalDayAndSwitchesDays() async throws {
        let library = FakePhotoLibrary(items: [
            // Journal day 17: from 05:00 on the 17th to 05:00 on the 18th.
            .init(asset: Self.libraryAsset("EARLY-17", at: Self.local("2026-12-17", 4)), original: [Data("a".utf8)]),
            .init(asset: Self.libraryAsset("NOON-17", at: Self.local("2026-12-17", 12)), original: [Data("b".utf8)]),
            .init(asset: Self.libraryAsset("NIGHT-17", at: Self.local("2026-12-18", 1)), original: [Data("c".utf8)]),
            .init(asset: Self.libraryAsset("NOON-18", at: Self.local("2026-12-18", 12)), original: [Data("d".utf8)]),
        ])
        let rig = Rig(library: library, immich: nil)
        defer { rig.folder.cleanUp() }

        // 01:30 on the 18th: the journal day is the 17th, and its photos include the one taken at 01:00.
        let model = rig.model(now: Self.local("2026-12-18", 1, 30))
        #expect(model.day == "2026-12-17")
        #expect(model.title == "Today's photos")
        #expect(!model.canGoForward)
        await model.load()
        #expect(model.cells.map(\.id) == ["library/NOON-17", "library/NIGHT-17"])

        // The day before: its night photo (04:00 on the 17th) belongs to it.
        model.previousDay()
        #expect(model.day == "2026-12-16")
        #expect(model.title == "Photos")
        #expect(model.canGoForward)
        await model.load()
        #expect(model.cells.map(\.id) == ["library/EARLY-17"])
        model.nextDay()
        #expect(model.day == "2026-12-17")
        model.nextDay()
        #expect(model.day == "2026-12-17")

        // At noon on the 18th, the journal day is the 18th.
        let noon = rig.model(now: Self.local("2026-12-18", 12))
        #expect(noon.day == "2026-12-18")
        await noon.load()
        #expect(noon.cells.map(\.id) == ["library/NOON-18"])

        // Opened for an entry's day (from the editor): that day, and the switcher still reaches today.
        let chosen = rig.model(day: "2026-03-01", purpose: .addToEntry, now: Self.local("2026-12-18", 12))
        #expect(chosen.day == "2026-03-01")
        #expect(chosen.canGoForward)
        #expect(chosen.lastDay == "2026-12-18")
        // Not a day: the journal day.
        #expect(rig.model(day: "2026-02-31", now: Self.local("2026-12-18", 12)).day == "2026-12-18")
    }

    @Test func immichDaySpansTwoSearchesFromFiveToFive() async throws {
        let ids = (0..<4).map { _ in UUID().uuidString.lowercased() }
        let assets = [
            Self.immich(ids[0], at: Self.local("2026-12-17", 4, 59)),  // journal day 16
            Self.immich(ids[1], at: Self.local("2026-12-17", 5)),
            Self.immich(ids[2], at: Self.local("2026-12-18", 4, 59)),
            Self.immich(ids[3], at: Self.local("2026-12-18", 5)),  // journal day 18
        ]
        let rig = Rig(library: FakePhotoLibrary(), immich: assets)
        defer { rig.folder.cleanUp() }
        let model = rig.model(now: Self.local("2026-12-18", 3))
        await model.load()
        #expect(model.cells.map(\.id) == ["immich/\(ids[1])", "immich/\(ids[2])"])
        // The two day searches run at the same time, so they can start in either order.
        #expect(rig.search?.dayCalls.sorted() == ["2026-12-17", "2026-12-18"])
        #expect(!model.immichOffline)
    }

    // MARK: Lists, labels and counts

    @Test func pendingAndImmichCellsAndCounts() async throws {
        let day = "2026-12-17"
        let ids = (0..<3).map { _ in UUID().uuidString.lowercased() }
        let library = FakePhotoLibrary(items: [
            .init(asset: Self.libraryAsset("BACKED-UP", at: Self.local(day, 9)), original: [Data("backed".utf8)]),
            .init(asset: Self.libraryAsset("NOT-YET", at: Self.local(day, 20)), original: [Data("new".utf8)]),
        ])
        let backedUp = ImmichFixtures.asset(
            id: ids[0], checksum: Self.sha1("backed"), takenAt: Self.local(day, 9), zone: .current)
        let assets = [
            backedUp,
            Self.immich(ids[1], at: Self.local(day, 10), type: .video, durationMs: 24_500),
            Self.immich(ids[2], at: Self.local(day, 11), live: true),
            // Not an Immich id: never shown, never linked.
            Self.immich("not-a-uuid", at: Self.local(day, 12)),
        ]
        let rig = Rig(library: library, immich: assets)
        defer { rig.folder.cleanUp() }
        let model = rig.model(now: Self.local("2026-12-17", 22))
        #expect(model.summary == "Looking for photos…")
        await model.load()

        #expect(
            model.cells.map(\.id) == ["immich/\(ids[0])", "immich/\(ids[1])", "immich/\(ids[2])", "library/NOT-YET"])
        #expect(model.cells.map(\.isOnIPhone) == [false, false, false, true])
        #expect(model.cells.map(\.type) == [.photo, .video, .livePhoto, .photo])
        #expect(model.cells[1].duration == 24.5)
        #expect(model.cells[0].duration == nil)
        #expect(model.cells[0].immichRef == MediaRef(link: .immich(assetId: ids[0]), type: .photo))
        #expect(model.cells[3].immichRef == nil)
        // Immich's wall time shows as the time of day where it was taken.
        #expect(Calendar.current.component(.hour, from: model.cells[1].time) == 10)
        #expect(model.summary == "From Immich · 2 photos, 1 video · 1 on iPhone")
        #expect(model.checking == nil)
        #expect(!model.isLoading)

        #expect(TodayPhotosModel.counts([]) == "no photos")
        #expect(TodayPhotosModel.list(["a", "b", "c"]) == "a, b and c")
        #expect(TodayPhotoCell.length(24) == "0:24")
        #expect(TodayPhotoCell.length(725) == "12:05")
        #expect(TodayPhotoCell.length(3723) == "1:02:03")
    }

    @Test func offlineImmichShowsLibraryOnlyWithNote() async throws {
        let day = "2026-12-17"
        let library = FakePhotoLibrary(items: [
            .init(asset: Self.libraryAsset("ONE", at: Self.local(day, 9)), original: [Data("1".utf8)]),
            .init(asset: Self.libraryAsset("TWO", at: Self.local(day, 10), type: .video), original: [Data("2".utf8)]),
        ])
        let rig = Rig(
            library: library, immich: [Self.immich(UUID().uuidString.lowercased(), at: Self.local(day, 9))],
            failure: .timedOut)
        defer { rig.folder.cleanUp() }
        let model = rig.model(now: Self.local(day, 22))
        await model.load()
        #expect(model.immichOffline)
        #expect(model.cells.map(\.id) == ["library/ONE", "library/TWO"])
        #expect(model.cells.allSatisfy { $0.isOnIPhone })
        #expect(model.summary == "On this iPhone · 1 photo, 1 video")
        // Offline: nothing is hashed.
        #expect(library.reads.isEmpty)

        // Immich not set: the same.
        let unset = Rig(library: library, immich: nil)
        defer { unset.folder.cleanUp() }
        let noImmich = unset.model(now: Self.local(day, 22))
        await noImmich.load()
        #expect(noImmich.immichOffline && noImmich.cells.count == 2)
    }

    @Test func accessIsAskedOnceAndDeniedShowsImmichOnly() async throws {
        let day = "2026-12-17"
        let id = UUID().uuidString.lowercased()
        let items: [FakePhotoLibrary.Item] = [
            .init(asset: Self.libraryAsset("ONE", at: Self.local(day, 9)), original: [Data("1".utf8)])
        ]
        // Not asked yet: the first load asks, the next does not.
        let asking = Rig(
            library: FakePhotoLibrary(access: .notDetermined, granted: .limited, items: items),
            immich: [Self.immich(id, at: Self.local(day, 8))])
        defer { asking.folder.cleanUp() }
        let model = asking.model(now: Self.local(day, 22))
        #expect(model.access == .notDetermined)
        await model.load()
        #expect(asking.library.accessRequests == 1)
        #expect(model.access == .limited)
        #expect(model.cells.map(\.id) == ["immich/\(id)", "library/ONE"])
        await model.load()
        #expect(asking.library.accessRequests == 1)

        // Refused: Immich's photos only.
        let denied = Rig(
            library: FakePhotoLibrary(access: .denied, items: items), immich: [Self.immich(id, at: Self.local(day, 8))])
        defer { denied.folder.cleanUp() }
        let closed = denied.model(now: Self.local(day, 22))
        await closed.load()
        #expect(closed.access == .denied)
        #expect(closed.cells.map(\.id) == ["immich/\(id)"])
        #expect(denied.library.accessRequests == 0)
        #expect(denied.library.listCalls == 0)
    }

    @Test func immichPhotosShowWhileTheIPhoneIsChecked() async throws {
        let day = "2026-12-17"
        let gate = TestGate()
        let ids = (0..<2).map { _ in UUID().uuidString.lowercased() }
        let library = FakePhotoLibrary(
            items: [
                .init(
                    asset: Self.libraryAsset("LONG-VIDEO", at: Self.local(day, 9), type: .video),
                    original: [Data("v".utf8)]),
                .init(asset: Self.libraryAsset("PHOTO", at: Self.local(day, 10)), original: [Data("p".utf8)]),
            ],
            beforeRead: { await gate.wait() })
        let rig = Rig(
            library: library,
            immich: [Self.immich(ids[0], at: Self.local(day, 8)), Self.immich(ids[1], at: Self.local(day, 11))])
        defer { rig.folder.cleanUp() }
        let model = rig.model(now: Self.local(day, 22))
        let loading = Task { await model.load() }

        // Immich's photos are there while the iPhone's are still hashed.
        #expect(await eventually { model.checking != nil })
        #expect(model.cells.map(\.id) == ["immich/\(ids[0])", "immich/\(ids[1])"])
        #expect(model.checking == DayPhotos.Checking(done: 0, total: 2))
        #expect(!model.isLoading)
        // A pick made now stays.
        model.toggle(model.cells[0])

        gate.open()
        await loading.value
        #expect(model.checking == nil)
        #expect(
            model.cells.map(\.id) == ["immich/\(ids[0])", "library/LONG-VIDEO", "library/PHOTO", "immich/\(ids[1])"])
        #expect(model.selection.map(\.id) == ["immich/\(ids[0])"])
        // Photos are hashed before videos.
        #expect(library.reads.map(\.id) == ["PHOTO", "LONG-VIDEO"])
    }

    @Test func dayPhotoUpdatesReportsProgressThenTheList() async throws {
        let day = "2026-12-17"
        let id = UUID().uuidString.lowercased()
        let library = FakePhotoLibrary(items: [
            .init(asset: Self.libraryAsset("A", at: Self.local(day, 9)), original: [Data("a".utf8)]),
            .init(asset: Self.libraryAsset("B", at: Self.local(day, 10)), original: [Data("b".utf8)]),
        ])
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let photos = LibraryPhotos(library: library, cacheFile: folder.url.appendingPathComponent("sums.json"))
        let search = FakeImmichSearch(assets: [Self.immich(id, at: Self.local(day, 8))])
        var lists: [DayPhotos] = []
        for await list in photos.dayPhotoUpdates(day, timeZone: .current, startHour: 5, immich: search) {
            lists.append(list)
        }
        #expect(lists.map(\.checking) == [
            DayPhotos.Checking(done: 0, total: 2), DayPhotos.Checking(done: 1, total: 2),
            DayPhotos.Checking(done: 2, total: 2), nil,
        ])
        #expect(lists.dropLast().allSatisfy { $0.items.map(\.id) == ["immich/\(id)"] })
        #expect(lists.last?.items.map(\.id) == ["immich/\(id)", "library/A", "library/B"])
        // The plain call gives only the list, as before.
        let plain = await photos.dayPhotos(day, timeZone: .current, startHour: 5, immich: search)
        #expect(plain == lists.last)
    }

    @Test func silentImmichShowsTheIPhoneAfterTheDeadline() async throws {
        let day = "2026-12-17"
        let id = UUID().uuidString.lowercased()
        let gate = TestGate()
        let library = FakePhotoLibrary(items: [
            .init(asset: Self.libraryAsset("ONE", at: Self.local(day, 9)), original: [Data("1".utf8)]),
            .init(asset: Self.libraryAsset("TWO", at: Self.local(day, 10)), original: [Data("2".utf8)]),
        ])
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let photos = LibraryPhotos(
            library: library, cacheFile: folder.url.appendingPathComponent("sums.json"),
            immichDeadline: .milliseconds(50))
        // An Immich that does not answer until the gate opens (a network that drops the packets).
        let search = FakeImmichSearch(
            assets: [Self.immich(id, at: Self.local(day, 8))], beforeDaySearch: { await gate.wait() })
        let model = TodayPhotosModel(
            library: photos, immich: search, placeNames: nil, now: Self.local(day, 22), timeZone: .current)
        let loading = Task { await model.load() }

        // After the deadline: the iPhone's photos, with the note, not hashed, while Immich still has not answered.
        #expect(await eventually { model.immichOffline && model.cells.count == 2 })
        #expect(model.cells.allSatisfy { $0.isOnIPhone })
        #expect(!model.isLoading)
        #expect(model.summary == "On this iPhone · 2 photos")
        #expect(library.reads.isEmpty)
        // Both day searches of a day that starts at 05:00 run at the same time.
        #expect(await eventually { search.dayCalls.count == 2 })
        // A pick made now stays.
        model.toggle(model.cells[1])

        // Immich answers late: its list replaces the offline one, then the iPhone's photos are checked.
        gate.open()
        await loading.value
        #expect(!model.immichOffline)
        #expect(model.checking == nil)
        #expect(model.cells.map(\.id) == ["immich/\(id)", "library/ONE", "library/TWO"])
        #expect(Set(library.reads.map(\.id)) == ["ONE", "TWO"])
        #expect(model.selection.map(\.id) == ["library/TWO"])
    }

    @Test func dayPhotoUpdatesAfterTheDeadline() async throws {
        let day = "2026-12-17"
        let id = UUID().uuidString.lowercased()
        let library = FakePhotoLibrary(items: [
            .init(asset: Self.libraryAsset("A", at: Self.local(day, 9)), original: [Data("a".utf8)])
        ])
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let photos = LibraryPhotos(
            library: library, cacheFile: folder.url.appendingPathComponent("sums.json"),
            immichDeadline: .milliseconds(20))

        // Immich answers (or fails) half a second after the deadline. The first list must come before that.
        func opensLater(_ gate: TestGate, _ opened: Flag) {
            Task {
                try? await Task.sleep(for: .milliseconds(500))
                opened.value = true
                gate.open()
            }
        }

        // Late answer: the offline list first, then the lists of an answering Immich.
        let lateGate = TestGate()
        let lateOpened = Flag(false)
        let late = FakeImmichSearch(
            assets: [Self.immich(id, at: Self.local(day, 8))], beforeDaySearch: { await lateGate.wait() })
        var lists: [DayPhotos] = []
        var firstBeforeAnswer = false
        opensLater(lateGate, lateOpened)
        for await list in photos.dayPhotoUpdates(day, timeZone: .current, startHour: 5, immich: late) {
            if lists.isEmpty { firstBeforeAnswer = !lateOpened.value }
            lists.append(list)
        }
        #expect(firstBeforeAnswer)
        #expect(lists.map(\.immichOffline) == [true, false, false, false])
        #expect(lists[0].items.map(\.id) == ["library/A"])
        #expect(lists[0].checking == nil)
        #expect(lists.map(\.checking) == [
            nil, DayPhotos.Checking(done: 0, total: 1), DayPhotos.Checking(done: 1, total: 1), nil,
        ])
        #expect(lists.last?.items.map(\.id) == ["immich/\(id)", "library/A"])

        // Late failure: the offline list is also the answer.
        let failGate = TestGate()
        let failOpened = Flag(false)
        let failing = FakeImmichSearch(failure: .timedOut, beforeDaySearch: { await failGate.wait() })
        var failed: [DayPhotos] = []
        var failedFirstBeforeAnswer = false
        opensLater(failGate, failOpened)
        for await list in photos.dayPhotoUpdates(day, timeZone: .current, startHour: 5, immich: failing) {
            if failed.isEmpty { failedFirstBeforeAnswer = !failOpened.value }
            failed.append(list)
        }
        #expect(failedFirstBeforeAnswer)
        #expect(failed.count == 2)
        #expect(failed.allSatisfy { $0.immichOffline && $0.items.map(\.id) == ["library/A"] })

        // An answer within the deadline gives no offline list.
        let answering = FakeImmichSearch(assets: [Self.immich(id, at: Self.local(day, 8))])
        let quick = await photos.dayPhotos(day, timeZone: .current, startHour: 5, immich: answering)
        #expect(!quick.immichOffline)
    }

    // MARK: Picking and adding

    @Test func selectionOrderBecomesTheEntryOrder() async throws {
        let day = "2026-12-17"
        let ids = (0..<2).map { _ in UUID().uuidString.lowercased() }
        let onIPhone = Self.libraryAsset("ONLY-HERE", at: Self.local(day, 20), point: Self.square)
        let library = FakePhotoLibrary(items: [.init(asset: onIPhone, original: [Data("only".utf8)])])
        let rig = Rig(
            library: library,
            immich: [
                Self.immich(ids[0], at: Self.local(day, 9), point: Self.market),
                Self.immich(ids[1], at: Self.local(day, 10), type: .video, point: Self.market, durationMs: 3000),
            ],
            places: [(Self.market, "Market"), (Self.square, "Square")])
        defer { rig.folder.cleanUp() }
        let model = rig.model(now: Self.local(day, 22))
        await model.load()
        #expect(model.finishTitle == "Skip")
        #expect(model.canFinish)
        #expect(!model.hasPicks)

        // Picked: the iPhone photo, the video, the photo; one off and on again goes last.
        let byId = Dictionary(uniqueKeysWithValues: model.cells.map { ($0.id, $0) })
        model.toggle(byId["library/ONLY-HERE"]!)
        model.toggle(byId["immich/\(ids[1])"]!)
        model.toggle(byId["immich/\(ids[0])"]!)
        model.toggle(byId["immich/\(ids[1])"]!)
        model.toggle(byId["immich/\(ids[1])"]!)
        #expect(model.isSelected(byId["immich/\(ids[0])"]!))
        #expect(model.finishTitle == "Add 2 photos and 1 video")

        #expect(await eventually { model.places.count == 2 && !model.isFindingPlaces })
        model.toggle(model.places[1])
        model.toggle(model.places[0])
        #expect(model.isChosen(model.places[0]))
        #expect(model.finishTitle == "Add 2 photos, 1 video and 2 places")

        let selection = try #require(await model.finish())
        let pending = PendingPhoto(
            localIdentifier: "ONLY-HERE", sha1Base64: Self.sha1("only"), capturedAt: onIPhone.capturedAt,
            pixelWidth: 4032, pixelHeight: 3024)
        #expect(selection.day == day)
        #expect(selection.media == [
            MediaRef(link: .pending(pending), type: .photo),
            MediaRef(link: .immich(assetId: ids[0]), type: .photo),
            MediaRef(link: .immich(assetId: ids[1]), type: .video),
        ])
        #expect(selection.places.map(\.name) == ["Square", "Market"])
        #expect(selection.places.allSatisfy { $0.source == .photo })
        #expect(selection.places[0].latitude == Self.square.latitude)

        // Picks stay when the day changes, and the new day's photos can be added to them.
        model.previousDay()
        await model.load()
        #expect(model.selection.count == 3 && model.chosenPlaces.count == 2)
        #expect((await model.finish())?.day == "2026-12-16")

        // From the editor, nothing picked: Add stays off.
        let fromEditor = rig.model(day: day, purpose: .addToEntry, now: Self.local(day, 22))
        #expect(fromEditor.finishTitle == "Add")
        #expect(!fromEditor.canFinish)
    }

    /// Close while the picks are being added: the adding stops and gives nothing to the entry.
    @Test func closeStopsAdding() async throws {
        let day = "2026-12-17"
        let gate = TestGate()
        let library = FakePhotoLibrary(
            items: [.init(asset: Self.libraryAsset("SLOW", at: Self.local(day, 9)), original: [Data("slow".utf8)])],
            beforeRead: { await gate.wait() })
        let rig = Rig(library: library, immich: nil)
        defer { rig.folder.cleanUp() }
        let model = rig.model(now: Self.local(day, 22))
        await model.load()
        model.toggle(model.cells[0])
        let adding = Task { await model.finish() }
        #expect(await eventually { model.isAdding })
        model.close()
        gate.open()
        #expect(await adding.value == nil)
        #expect(!model.isAdding)
        // A closed sheet adds nothing, also when Add runs again.
        #expect(await model.finish() == nil)
    }

    @Test func unreadablePhotoKeepsTheSheetOpen() async throws {
        let day = "2026-12-17"
        // Its original cannot be read (for example only in iCloud, offline).
        let library = FakePhotoLibrary(items: [
            .init(asset: Self.libraryAsset("ICLOUD", at: Self.local(day, 9)), original: nil)
        ])
        let rig = Rig(library: library, immich: nil)
        defer { rig.folder.cleanUp() }
        let model = rig.model(now: Self.local(day, 22))
        await model.load()
        model.toggle(model.cells[0])
        #expect(await model.finish() == nil)
        #expect(model.addFailures == 1)
        #expect(model.selection.count == 1)
        #expect(!model.isAdding)
    }

    // MARK: Places

    @Test func placesAreGroupedAndDeduplicatedByName() async throws {
        let day = "2026-12-17"
        let near = GeoPoint(latitude: Self.market.latitude + 0.0005, longitude: Self.market.longitude)  // ~55 m
        let library = FakePhotoLibrary(items: [
            .init(
                asset: Self.libraryAsset("AT-MARKET", at: Self.local(day, 12), point: near), original: [Data("m".utf8)]),
            .init(asset: Self.libraryAsset("NO-GPS", at: Self.local(day, 13)), original: [Data("n".utf8)]),
        ])
        let rig = Rig(
            library: library,
            immich: [
                Self.immich(UUID().uuidString.lowercased(), at: Self.local(day, 8, 40), point: Self.market),
                Self.immich(UUID().uuidString.lowercased(), at: Self.local(day, 11, 15), point: Self.market),
                Self.immich(UUID().uuidString.lowercased(), at: Self.local(day, 18), point: Self.square),
                // Far from the market, but the same name (accents and case aside): one place.
                Self.immich(UUID().uuidString.lowercased(), at: Self.local(day, 19), point: Self.beach),
            ],
            places: [(Self.market, "Pinheiros market"), (Self.square, "Praça"), (Self.beach, "PINHEIROS MARKET")])
        defer { rig.folder.cleanUp() }
        let model = rig.model(now: Self.local(day, 22))
        await model.load()
        #expect(await eventually { !model.isFindingPlaces && model.places.count == 2 })
        let market = model.places[0]
        #expect(market.place.name == "Pinheiros market")
        #expect(market.count == 4)
        #expect(market.first == Self.local(day, 8, 40))
        #expect(market.last == Self.local(day, 19))
        #expect(market.place.latitude == Self.market.latitude)
        #expect(model.places[1].place.name == "Praça")
        #expect(TodayPhotosView.placeDetail(model.places[1]).hasSuffix("· 1 photo"))
        // One lookup per spot, one at a time.
        #expect(rig.naming.calls.count == 3)
        #expect(rig.naming.mostAtOnce == 1)

        // The same day again: from the cache, no new lookup.
        let again = rig.model(now: Self.local(day, 22))
        await again.load()
        #expect(await eventually { !again.isFindingPlaces && again.places.count == 2 })
        #expect(rig.naming.calls.count == 3)
    }

    @Test func spotsAndNames() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let photos: [(point: GeoPoint, time: Date)] = [
            (Self.market, t0),
            (GeoPoint(latitude: Self.market.latitude + 0.001, longitude: Self.market.longitude), t0 + 60),  // ~110 m
            (Self.square, t0 + 120),
            (GeoPoint(latitude: Self.market.latitude + 0.003, longitude: Self.market.longitude), t0 + 180),  // ~330 m
        ]
        let spots = PhotoPlaces.spots(photos)
        #expect(spots.map(\.count) == [2, 1, 1])
        #expect(spots[0].first == t0 && spots[0].last == t0 + 60)
        #expect(Self.market.distance(to: Self.square) > 900 && Self.market.distance(to: Self.square) < 1100)

        // At most 8 lookups: the spots with the most photos, in time order.
        let many = (0..<12).map { index in
            PhotoPlaces.Spot(
                point: GeoPoint(latitude: Double(index), longitude: 1), first: t0 + Double(index),
                last: t0 + Double(index), count: index == 11 ? 5 : 1)
        }
        let picked = PhotoPlaces.toLookUp(many)
        #expect(picked.count == PhotoPlaces.maxLookups)
        #expect(picked.last?.count == 5)
        #expect(picked.map(\.first) == picked.map(\.first).sorted())

        #expect(PhotoPlaces.nameKey(" Praça Benedito ") == PhotoPlaces.nameKey("praca benedito"))
        #expect(GeoPoint(latitude: 0.0 as Double?, longitude: 0.0) == nil)
        #expect(GeoPoint(latitude: 91.0 as Double?, longitude: 0.0) == nil)
        #expect(GeoPoint(latitude: nil, longitude: 1.0) == nil)
    }

    @Test func placeNamesCacheOneAtATimeAndClear() async throws {
        let naming = FakePlaceNaming([(Self.market, "Market")])
        let names = PlaceNames(naming: naming, capacity: 2)
        // Ten callers at once: one lookup, the others wait and use its answer.
        await withTaskGroup(of: PlaceLookup.self) { group in
            for _ in 0..<10 { group.addTask { await names.lookUp(Self.market) } }
            for await result in group { #expect(result == .named(PlaceName(name: "Market", address: "Town"))) }
        }
        #expect(naming.calls.count == 1)
        #expect(await names.lookUp(Self.square) == .unnamed)
        #expect(names.cached(Self.square) == .unnamed)
        #expect(naming.calls.count == 2)

        // A failure is not kept: the next lookup asks again.
        naming.failing.value = true
        #expect(await names.lookUp(Self.beach) == .failed)
        #expect(names.cached(Self.beach) == nil)
        naming.failing.value = false
        #expect(await names.lookUp(Self.beach) == .unnamed)
        // Capacity 2: the oldest went.
        #expect(names.cached(Self.market) == nil)
        #expect(naming.mostAtOnce == 1)

        // The lock empties it.
        names.clear()
        #expect(names.cached(Self.beach) == nil)
        #expect(names.lookupCount == naming.calls.count)
    }
}
