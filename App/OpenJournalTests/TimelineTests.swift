import Foundation
import OpenJournalCore
import SwiftUI
import Testing
import UIKit
@testable import OpenJournal

/// The timeline (screen 1) and the reading view (screen 4): collage layouts, journal-day order, card content,
/// offline rendering, and delete with the shown entry.
@MainActor
struct TimelineTests {
    private static let written = Date(timeIntervalSince1970: 1_797_516_309)

    private func entry(
        _ day: String, title: String? = nil, body: String = "", media: [MediaRef] = [], places: [Place] = [],
        extras: [Extra] = [], source: String? = nil, createdAt: Date = TimelineTests.written,
        timeZone: String = "America/Sao_Paulo"
    ) -> Entry {
        Entry(
            id: UUID(), day: day, timeZone: timeZone, createdAt: createdAt, updatedAt: createdAt, title: title,
            body: body, media: media, places: places, extras: extras, source: source)
    }

    private static let market = Place(
        name: "Pinheiros market", address: "Pinheiros", latitude: -23.5617, longitude: -46.6917, source: .photo)

    private static func immich(_ number: Int, _ type: MediaType = .photo) -> MediaRef {
        MediaRef(link: .immich(assetId: String(format: "6f1c2a50-%04d-4a8e-9c1d-%012d", number, number)), type: type)
    }

    private static func pending(_ id: String) -> MediaRef {
        MediaRef(
            link: .pending(
                PendingPhoto(
                    localIdentifier: id, sha1Base64: "AAAAAAAAAAAAAAAAAAAAAAAAAAA=", capturedAt: written,
                    pixelWidth: 4032, pixelHeight: 3024)),
            type: .photo)
    }

    // MARK: Collage

    @Test func collageLayoutForCounts() {
        typealias Layout = CollageLayout
        func media(_ index: Int, more: Int = 0) -> Layout.Cell { .media(index: index, more: more) }

        #expect(Layout.make(mediaCount: 0, hasPlace: false) == .none)
        #expect(Layout.make(mediaCount: 0, hasPlace: true) == Layout(shape: .single, cells: [.map]))
        #expect(Layout.make(mediaCount: 1, hasPlace: false) == Layout(shape: .single, cells: [media(0)]))
        #expect(Layout.make(mediaCount: 1, hasPlace: true) == Layout(shape: .pair, cells: [media(0), .map]))
        #expect(Layout.make(mediaCount: 2, hasPlace: false) == Layout(shape: .pair, cells: [media(0), media(1)]))
        #expect(Layout.make(mediaCount: 2, hasPlace: true) == Layout(shape: .trio, cells: [media(0), media(1), .map]))
        #expect(
            Layout.make(mediaCount: 3, hasPlace: false) == Layout(shape: .trio, cells: [media(0), media(1), media(2)]))
        #expect(
            Layout.make(mediaCount: 3, hasPlace: true)
                == Layout(shape: .trio, cells: [media(0), media(1, more: 1), .map]))
        #expect(
            Layout.make(mediaCount: 4, hasPlace: false)
                == Layout(shape: .trio, cells: [media(0), media(1), media(2, more: 1)]))
        #expect(
            Layout.make(mediaCount: 4, hasPlace: true)
                == Layout(shape: .trio, cells: [media(0), media(1, more: 2), .map]))
        #expect(
            Layout.make(mediaCount: 12, hasPlace: false)
                == Layout(shape: .trio, cells: [media(0), media(1), media(2, more: 9)]))
        #expect(Layout.make(mediaCount: -1, hasPlace: false) == .none)

        // What is shown plus "+N" always counts every photo and video: none is dropped.
        for count in 0...12 {
            for hasPlace in [false, true] {
                let layout = Layout.make(mediaCount: count, hasPlace: hasPlace)
                let more = layout.cells.reduce(0) { sum, cell in
                    if case .media(_, let more) = cell { return sum + more }
                    return sum
                }
                #expect(layout.mediaShown + more == count)
                #expect(layout.cells.contains(.map) == hasPlace)
            }
        }

        #expect(CollageView.cellLabel([Self.immich(1), Self.immich(2, .video)], index: 1, more: 0) == "Open video 2 of 2")
        #expect(CollageView.cellLabel([Self.immich(1)], index: 0, more: 2) == "Open 2 more photos")
        // The media under "+N" are those after the cell: their kind names them.
        let mixed = [Self.immich(1), Self.immich(2), Self.immich(3), Self.immich(4, .video), Self.immich(5)]
        #expect(CollageView.cellLabel(mixed, index: 2, more: 2) == "Open 2 more photos and videos")
        let videos = [Self.immich(1), Self.immich(2), Self.immich(3), Self.immich(4, .video), Self.immich(5, .video)]
        #expect(CollageView.cellLabel(videos, index: 2, more: 2) == "Open 2 more videos")
        #expect(CollageView.cellLabel(Array(videos.prefix(4)), index: 2, more: 1) == "Open 1 more video")
        let live = [Self.immich(1), Self.immich(2), Self.immich(3), Self.immich(4, .livePhoto)]
        #expect(CollageView.cellLabel(live, index: 2, more: 1) == "Open 1 more photo")
        #expect(
            CollageView.cellLabel([Self.pending("A/L0/001")], index: 0, more: 0)
                == "Open photo 1 of 1, still on this iPhone")
    }

    // MARK: Journal days

    @Test func timelineGroupsByJournalDay() throws {
        // Written after midnight about the day before: it belongs to that day, whatever `createdAt` says.
        let late = entry("2026-12-16", title: "Evening", createdAt: Self.written.addingTimeInterval(86_400))
        let morning = entry("2026-12-17", title: "Morning", createdAt: Self.written)
        let november = entry("2026-11-30", title: "November", createdAt: Self.written.addingTimeInterval(9_000))
        let old = entry("2013-05-01", title: "Old", createdAt: Self.written.addingTimeInterval(99_000))

        // In the repository's order (newest day first).
        let sections = Timeline.sections([morning, late, november, old], today: "2026-12-17")
        #expect(sections.map(\.id) == ["2026-12", "2026-11", "2013-05"])
        #expect(sections.map(\.title) == [nil, Timeline.monthTitle("2026-11"), Timeline.monthTitle("2013-05")])
        #expect(sections[0].entries.map(\.title) == ["Morning", "Evening"])

        // Out of order (for example by `createdAt`): sorted by the journal day, never by the time written.
        let shuffled = Timeline.sections([old, late, november, morning], today: "2026-12-17")
        #expect(shuffled.flatMap(\.entries).map(\.title) == ["Morning", "Evening", "November", "Old"])
        #expect(Timeline.sections([], today: "2026-12-17").isEmpty)

        // The card shows the journal day.
        #expect(EntryCardContent(entry: late, today: "2026-12-17").dayText == "Yesterday")
        let lateTitle = try #require(EntryDay.date(from: "2026-11-30")).formatted(.dateTime.day().month(.wide))
        #expect(EntryCardContent(entry: november, today: "2026-12-17").dayText == lateTitle)
    }

    @Test func relativeDayTitles() throws {
        #expect(EntryDay.relativeTitle("2026-12-17", today: "2026-12-17") == "Today")
        #expect(EntryDay.relativeTitle("2026-12-16", today: "2026-12-17") == "Yesterday")
        let sunday = try #require(EntryDay.date(from: "2026-12-13"))
        #expect(EntryDay.relativeTitle("2026-12-13", today: "2026-12-17") == sunday.formatted(.dateTime.weekday(.wide)))
        // A week or more: the date; another year: with the year. Across a new year, the day before is still
        // "Yesterday".
        #expect(!EntryDay.relativeTitle("2026-12-10", today: "2026-12-17").contains("2026"))
        #expect(EntryDay.relativeTitle("2019-12-10", today: "2026-12-17").contains("2019"))
        #expect(EntryDay.relativeTitle("2026-12-31", today: "2027-01-01") == "Yesterday")
        // A day after today (another time zone's device): the date, never "Today".
        #expect(EntryDay.relativeTitle("2026-12-18", today: "2026-12-17") != "Today")
        #expect(EntryDay.relativeTitle("not a day", today: "2026-12-17") == "not a day")
        #expect(EntryDay.headerTitle("2026-12-17").contains("17"))
    }

    @Test func entryTimeFitsTheJournalDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Sao_Paulo"))
        func at(_ day: Int, _ hour: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: 42)))
        }
        // Written on the day, or after midnight before 05:00 about the day before: the time shows.
        #expect(EntryDay.timeText(of: entry("2026-12-16", createdAt: try at(16, 18))) != nil)
        #expect(EntryDay.timeText(of: entry("2026-12-16", createdAt: try at(17, 1))) != nil)
        // Moved to another day, or imported with a time that does not fit (midnight UTC): no time.
        #expect(EntryDay.timeText(of: entry("2026-12-10", createdAt: try at(16, 18))) == nil)
        #expect(EntryDay.timeText(of: entry("2026-12-16", createdAt: try at(17, 9))) == nil)
        let importedMidnight = Date(timeIntervalSince1970: 1_772_755_200)  // 2026-03-06T00:00:00Z
        #expect(EntryDay.timeText(of: entry("2026-03-06", createdAt: importedMidnight)) == nil)
        #expect(EntryView.dateLine(entry("2026-12-10", createdAt: try at(16, 18))) == EntryDay.longTitle("2026-12-10"))
    }

    /// An Apple Journal entry's `createdAt` is a photo's capture time or 21:00, not when it was written: the day list
    /// and the reading view show no time for it.
    @Test func importedEntryShowsNoTime() throws {
        let zone = try #require(TimeZone(identifier: "America/Sao_Paulo"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let at = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 18, minute: 42)))
        var style = Date.FormatStyle.dateTime.hour().minute()
        style.timeZone = zone
        let time = at.formatted(style)

        let written = entry("2026-12-16", source: "iphone", createdAt: at)
        #expect(EntryDay.timeText(of: written) == time)
        #expect(EntryView.dateLine(written) == "\(EntryDay.longTitle("2026-12-16")) · \(time)")

        let imported = entry("2026-12-16", source: "apple-journal:2026-12-16-walk", createdAt: at)
        #expect(EntryDay.timeText(of: imported) == nil)
        #expect(EntryView.dateLine(imported) == EntryDay.longTitle("2026-12-16"))
    }

    /// A title that is still its day's default ("Thursday, 17 Dec 2026") says the date: the timeline card, the list
    /// rows (search, a place's entries, Stats) and the reading view leave out their own date. A typed title, no title
    /// and another day's default title keep it.
    @Test func dateTitleHidesTheDate() throws {
        let gb = Locale(identifier: "en_GB")
        let day = "2026-12-17"
        let dayTitle = try #require(EntryDay.defaultTitle(for: day, locale: gb))
        #expect(dayTitle == "Thursday, 17 Dec 2026")
        #expect(EntryDay.isDateTitle(dayTitle, of: day, locale: gb))
        #expect(EntryDay.isDateTitle("  \(dayTitle) ", of: day, locale: gb))
        #expect(!EntryDay.isDateTitle(nil, of: day, locale: gb))
        #expect(!EntryDay.isDateTitle(" ", of: day, locale: gb))
        #expect(!EntryDay.isDateTitle("Market day", of: day, locale: gb))
        #expect(!EntryDay.isDateTitle(dayTitle, of: "2026-12-16", locale: gb))

        // The timeline card: the place only, or nothing; the title stays.
        let dated = entry(day, title: dayTitle, body: "- Gym", places: [Self.market])
        let card = EntryCardContent(entry: dated, today: day, locale: gb)
        #expect(card.title == dayTitle && card.titleIsDate)
        #expect(card.footer == "Pinheiros market")
        #expect(EntryCardContent(entry: entry(day, title: dayTitle), today: day, locale: gb).footer.isEmpty)
        let typed = entry(day, title: "Market day", places: [Self.market])
        #expect(EntryCardContent(entry: typed, today: day, locale: gb).footer == "Today · Pinheiros market")
        #expect(EntryCardContent(entry: entry(day), today: day, locale: gb).footer == "Today")

        // The list rows.
        let long = EntryDay.dateTitle(day, style: .long, locale: gb)
        #expect(long == "17 December 2026")
        let placeOnly = EntryListRow.footer(day: day, title: dayTitle, rest: ["Pinheiros market"], locale: gb)
        #expect(placeOnly == "Pinheiros market")
        #expect(EntryListRow.footer(day: day, title: dayTitle, locale: gb).isEmpty)
        let typedRow = EntryListRow.footer(day: day, title: "Market day", rest: [nil, "250 words"], locale: gb)
        #expect(typedRow == "\(long) · 250 words")
        #expect(EntryListRow.footer(day: day, title: nil, locale: gb) == long)

        // The reading view: only the time it was written.
        let time = try #require(EntryDay.timeText(of: dated))
        #expect(EntryView.dateLine(dated, locale: gb) == time)
        #expect(EntryView.dateLine(typed, locale: gb) == "\(EntryDay.longTitle(day, locale: gb)) · \(time)")
        let imported = entry(day, title: dayTitle, source: "apple-journal:2026-12-17-walk")
        #expect(EntryView.dateLine(imported, locale: gb).isEmpty)
    }

    // MARK: Cards

    @Test func cardContentShowsBadgesAndText() {
        let body = "First line with **bold**\n\n- one\n- two\nthree\nfour\nfive\nsix\nseven"
        let imported = entry(
            "2026-12-15", title: "  Rainy Thursday ", body: body,
            media: [Self.pending("A/L0/001"), Self.immich(1), Self.pending("B/L0/001"), Self.immich(2, .video)],
            places: [Self.market], extras: [Extra(kind: "mood", text: "Calm, Content · Family")],
            source: "apple-journal:2026-12-15-rain")
        let card = EntryCardContent(entry: imported, today: "2026-12-17")
        #expect(card.title == "Rainy Thursday")
        // At most six lines that have words, as written (single newlines kept; the card draws the Markdown).
        #expect(card.preview == "First line with **bold**\n- one\n- two\nthree\nfour\nfive")
        #expect(card.pendingCount == 2)
        #expect(EntryCardContent.pendingText(card.pendingCount) == "2 photos still on iPhone")
        #expect(EntryCardContent.pendingText(1) == "1 photo still on iPhone")
        #expect(card.mood == "Calm, Content")
        #expect(card.isImported)
        #expect(card.placeName == "Pinheiros market")
        #expect(card.footer.hasSuffix(" · Pinheiros market"))
        #expect(card.layout == CollageLayout.make(mediaCount: 4, hasPlace: true))

        let plain = entry("2026-12-17", body: String(repeating: "word ", count: 200), source: "iphone")
        let plainCard = EntryCardContent(entry: plain, today: "2026-12-17")
        #expect(plainCard.title == nil)
        #expect(plainCard.preview.count == EntryCardContent.previewCharacters)
        #expect(plainCard.footer == "Today")
        #expect(plainCard.mood == nil)
        #expect(!plainCard.isImported)
        #expect(plainCard.layout == .none)
        #expect(!EntryCardContent.isImported(entry("2026-12-17", source: "apple-journal-like")))
        #expect(!EntryCardContent.isImported(entry("2026-12-17", source: nil)))

        // The reading view draws single newlines as line breaks and "- " lines as list items.
        let rendered = String(MarkdownRendering.attributed("Grateful for:\n- figs\n- rain").characters)
        #expect(rendered == "Grateful for:\n• figs\n• rain")
        #expect(ExtraRow.title("workout") == "Workout")
        #expect(ExtraRow.title("tide") == "Tide")
        #expect(ExtraRow.systemImage("music") == "music.note")
    }

    // MARK: Offline

    /// Review focus 3: the server and Immich cannot be reached. The timeline still lists every entry with its
    /// collage and badges, the pictures show placeholders (or the iPhone's own photo), and no link is removed.
    @Test func offlineTimelineRenders() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let immich = FakeImmichServer(failure: .notConnectedToInternet)
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        try vault.store("token", for: .deviceToken)
        try vault.store("immich", for: .immichAPIKey)
        var config = AppConfig(defaults: UserDefaults(suiteName: "TimelineTests-\(UUID().uuidString)")!)
        config.serverURL = URL(string: "https://journal.example.test")
        config.immichURL = immich.url
        let onIPhone = LibraryAsset(
            localIdentifier: "A/L0/001", type: .photo, capturedAt: Self.written, modifiedAt: nil, pixelWidth: 4032,
            pixelHeight: 3024, duration: 0)
        let library = LibraryPhotos(
            library: FakePhotoLibrary(items: [.init(asset: onIPhone, original: nil)], picture: TestPictures.image()),
            cacheFile: folder.url.appendingPathComponent("checksums.json"))
        let model = AppModel(
            vault: vault, config: config, storeDirectory: folder.url.appendingPathComponent("store"),
            makeAPI: { _, _ in TimelineOfflineAPI() }, thumbnails: ThumbnailStore(directory: folder.url),
            library: library, mediaSession: immich.session, notifications: FakeNotifications(), marker: .temporary(),
            moodInferrer: nil)
        await model.unlock()
        await model.syncTask?.value
        #expect(model.syncNote == .offline)
        let repository = try #require(model.repository)
        let media = try #require(model.media)

        let today = EntryDay.journalDay(for: Date())
        let saved = [
            try await repository.save(
                entry(
                    today, title: "Market day", body: "Figs.", media: [Self.immich(1), Self.immich(3, .video)],
                    places: [Self.market]), original: nil),
            try await repository.save(
                entry("2026-11-02", title: "Late swim", media: [Self.pending("A/L0/001"), Self.immich(7)]),
                original: nil),
            try await repository.save(
                entry(
                    "2019-05-01", body: "Rain.", extras: [Extra(kind: "mood", text: "Calm")],
                    source: "apple-journal:x"), original: nil),
        ]
        // The pending-link run after a sync finds Immich offline and changes nothing.
        model.resolvePending()
        await model.resolveTask?.value

        let sections = Timeline.sections(repository.entries, today: today)
        #expect(sections.flatMap(\.entries).map(\.id) == saved.map(\.id))
        let cards = sections.flatMap(\.entries).map { EntryCardContent(entry: $0, today: today) }
        #expect(cards.map(\.layout.shape) == [.trio, .pair, .none])
        #expect(cards.map(\.pendingCount) == [0, 1, 0])
        #expect(cards[2].isImported && cards[2].mood == "Calm")

        // Pictures: Immich's are the offline placeholder (never "missing"); the iPhone's own photo still shows.
        let immichPicture = MediaImageModel(ref: Self.immich(1), size: .thumbnail, media: media, library: library)
        await immichPicture.load()
        #expect(immichPicture.state == .offline(nil))
        let iPhonePicture = MediaImageModel(
            ref: Self.pending("A/L0/001"), size: .thumbnail, media: media, library: library)
        await iPhonePicture.load()
        if case .image = iPhonePicture.state {} else { Issue.record("The photo on this iPhone should show") }

        // The cards and the reading view draw offline.
        let timeline = VStack(spacing: 12) {
            ForEach(repository.entries, id: \.id) { entry in
                EntryCard(
                    entry: entry, content: EntryCardContent(entry: entry, today: today),
                    badges: SyncNotices.badges(
                        for: entry, unsyncedIDs: repository.unsyncedIDs,
                        notSent: SyncNotices(repository: repository).notSent),
                    edit: {}, delete: {})
            }
        }
        .frame(width: 390)
        .environment(\.mediaLoader, media)
        .environment(\.pendingPhotoLoader, library)
        .environment(\.mapSnapshots, model.mapSnapshots)
        let image = try #require(ImageRenderer(content: timeline).uiImage)
        #expect(image.size.width > 0)
        let reading = EntryView(
            entryID: saved[0].id, repository: repository, edit: { _ in }, changed: {}, deleted: {})
            .frame(width: 390, height: 844)
            .environment(\.mediaLoader, media)
        #expect(ImageRenderer(content: reading).uiImage != nil)

        // No link was removed or changed, in memory or in the store.
        #expect(repository.entries.map(\.media) == saved.map(\.media))
        #expect(repository.unsyncedIDs == Set(saved.map(\.id)))
        try await repository.load()
        #expect(repository.entries.map(\.media) == saved.map(\.media))
        #expect(repository.entries.map(\.places) == saved.map(\.places))
    }

    // MARK: Delete

    @Test func deleteUsesTheShownEntry() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        try vault.store("token", for: .deviceToken)
        try vault.store("immich", for: .immichAPIKey)
        var config = AppConfig(defaults: UserDefaults(suiteName: "TimelineTests-\(UUID().uuidString)")!)
        config.serverURL = URL(string: "https://journal.example.test")
        config.immichURL = URL(string: "https://immich.example.test")
        let api = InMemoryJournalAPI()
        let model = AppModel(
            vault: vault, config: config, storeDirectory: folder.url, makeAPI: { _, _ in api },
            makeKeyringServer: { _, _ in api }, notifications: FakeNotifications(), marker: .temporary(),
            moodInferrer: nil)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)

        let shown = try await repository.save(entry("2026-12-16", title: "Shown"), original: nil)
        var edit = shown
        edit.title = "Changed on another device"
        let changed = try await repository.save(edit, original: shown)

        // The card or the reading view showed the older version: refused, nothing changes.
        #expect(await EntryDeletion.delete(shown, in: repository) == .changed)
        #expect(repository.entries.map(\.title) == ["Changed on another device"])
        #expect(!EntryDeletion.message(.changed).isEmpty)

        // The version shown now: deleted.
        #expect(await EntryDeletion.delete(changed, in: repository) == .deleted)
        #expect(repository.entries.isEmpty)

        // A locked journal deletes nothing.
        let other = try await repository.save(entry("2026-12-15", title: "Other"), original: nil)
        model.lockNow()
        #expect(await EntryDeletion.delete(other, in: repository) == .failed)
    }

    // MARK: Map tiles

    @Test func mapTilesStayInMemoryAndGoOnLock() async throws {
        let calls = Counter()
        let snapshots = MapSnapshots { _ in
            calls.increment()
            return TestPictures.image()
        }
        let key = MapSnapshots.Key(
            point: GeoPoint(latitude: -23.5617, longitude: -46.6917), width: 72, height: 72, dark: false, scale: 3)
        #expect(snapshots.cached(key) == nil)
        #expect(await snapshots.snapshot(key) != nil)
        #expect(await snapshots.snapshot(key) != nil)
        #expect(calls.value == 1)
        snapshots.clear()
        #expect(snapshots.cached(key) == nil)

        // A snapshot that finishes after a clear (a lock) is not kept.
        let gate = Gate()
        let slow = MapSnapshots { _ in
            await gate.wait()
            return TestPictures.image()
        }
        let running = Task { await slow.snapshot(key) }
        while await !gate.hasWaiter { await Task.yield() }
        slow.clear()
        await gate.open()
        #expect(await running.value == nil)
        #expect(slow.cached(key) == nil)

        // The app's tiles are emptied by the lock.
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        try vault.store("token", for: .deviceToken)
        try vault.store("immich", for: .immichAPIKey)
        var config = AppConfig(defaults: UserDefaults(suiteName: "TimelineTests-\(UUID().uuidString)")!)
        config.serverURL = URL(string: "https://journal.example.test")
        config.immichURL = URL(string: "https://immich.example.test")
        let api = InMemoryJournalAPI()
        let model = AppModel(
            vault: vault, config: config, storeDirectory: folder.url, makeAPI: { _, _ in api },
            makeKeyringServer: { _, _ in api }, notifications: FakeNotifications(), marker: .temporary(),
            moodInferrer: nil)
        await model.unlock()
        model.mapSnapshots.store(TestPictures.image(), for: key)
        #expect(model.mapSnapshots.cached(key) != nil)
        model.lockNow()
        #expect(model.mapSnapshots.cached(key) == nil)
    }
}

// MARK: Fix round 1: picture sizes and the map cache

extension TimelineTests {
    /// The reading view loads Immich's preview in every cell; a card's large cell loads the preview scaled down to the
    /// cell's pixels; a card's small cells load thumbnails.
    @Test func cellPictureSizes() throws {
        let large = CGSize(width: 234, height: 180)
        let small = CGSize(width: 117, height: 88)
        let edgeLarge = CollageView.picture(style: .edge, isLarge: true, cell: CGSize(width: 268, height: 380), scale: 3)
        let edgeSmall = CollageView.picture(style: .edge, isLarge: false, cell: small, scale: 3)
        #expect(edgeLarge == CollageView.Picture(size: .preview, fill: nil))
        #expect(edgeSmall == CollageView.Picture(size: .preview, fill: nil))
        #expect(
            CollageView.picture(style: .card, isLarge: true, cell: large, scale: 3)
                == CollageView.Picture(size: .preview, fill: PixelSize(width: 702, height: 540)))
        #expect(
            CollageView.picture(style: .card, isLarge: true, cell: CGSize(width: 233.4, height: 180), scale: 2)
                == CollageView.Picture(size: .preview, fill: PixelSize(width: 467, height: 360)))
        #expect(
            CollageView.picture(style: .card, isLarge: false, cell: small, scale: 3)
                == CollageView.Picture(size: .thumbnail, fill: nil))
        // Before layout (no size yet) a card cell never asks for a whole preview.
        #expect(
            CollageView.picture(style: .card, isLarge: true, cell: .zero, scale: 3)
                == CollageView.Picture(size: .thumbnail, fill: nil))
        #expect(PixelSize(points: .zero, scale: 3) == nil)
    }

    /// A picture decoded for a cell is just big enough to fill it, never larger than the cell needs and never larger
    /// than the picture itself; the memory never keeps the whole preview for a card.
    @Test func scaledDecodeNeverExceedsTheCell() async throws {
        func pixels(_ image: UIImage) -> CGSize {
            CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        }
        let cell = PixelSize(width: 300, height: 200)
        let wide = TestPictures.png(width: 2000, height: 1500)
        let wideImage = try #require(ThumbnailStore.decode(wide, fill: cell))
        #expect(pixels(wideImage).width <= 300 && pixels(wideImage).height <= 225)
        #expect(pixels(wideImage).width >= 300 && pixels(wideImage).height >= 200)
        #expect(cell.longSideToFill(sourceWidth: 2000, sourceHeight: 1500) == 300)

        let tall = TestPictures.png(width: 1500, height: 2000)
        let tallImage = try #require(ThumbnailStore.decode(tall, fill: cell))
        #expect(max(pixels(tallImage).width, pixels(tallImage).height) <= 400)
        #expect(pixels(tallImage).width >= 300)

        // Smaller than the cell: never scaled up.
        let tiny = try #require(ThumbnailStore.decode(TestPictures.png(width: 120, height: 90), fill: cell))
        #expect(pixels(tiny) == CGSize(width: 120, height: 90))
        #expect(cell.longSideToFill(sourceWidth: 120, sourceHeight: 90) == 120)
        #expect(ThumbnailStore.decode(Data("not a picture".utf8), fill: cell) == nil)

        // Through the media layer: Immich's preview file is kept on disk once; the memory keeps only the picture for
        // the cell, and no whole preview.
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let id = "6f1c2a50-0001-4a8e-9c1d-000000000001"
        let server = FakeImmichServer(pictures: [id: wide])
        let store = ThumbnailStore(directory: folder.url)
        let media = server.media(store: store)
        let card = try await media.image(id: id, size: .preview, fill: cell)
        #expect(pixels(card).width <= 300 && pixels(card).height <= 225)
        #expect(media.cachedImage(id: id, size: .preview, fill: cell) != nil)
        #expect(media.cachedImage(id: id, size: .preview) == nil)
        #expect(store.memoryCount == 1)
        #expect(folder.files == [ThumbnailKey(assetId: id, size: .preview).fileName])
        // The viewer's whole preview comes from the same file, without asking Immich again.
        let requests = server.requests.count
        let whole = try await media.image(id: id, size: .preview)
        #expect(pixels(whole) == CGSize(width: 2000, height: 1500))
        #expect(server.requests.count == requests)
        #expect(
            ThumbnailKey(assetId: id, size: .preview, fill: cell).fileName
                == ThumbnailKey(assetId: id, size: .preview).fileName)

        // A photo still on this iPhone is asked for at the size that fills the cell in either orientation.
        let photo = LibraryAsset(
            localIdentifier: "P/L0/001", type: .photo, capturedAt: Self.written, modifiedAt: nil, pixelWidth: 4032,
            pixelHeight: 3024, duration: 0)
        let fake = FakePhotoLibrary(items: [.init(asset: photo, original: nil)], picture: TestPictures.image())
        let library = LibraryPhotos(library: fake, cacheFile: folder.url.appendingPathComponent("checksums.json"))
        let cardCell = PixelSize(width: 702, height: 540)
        let pending = PendingPhoto(
            localIdentifier: "P/L0/001", sha1Base64: "AAAAAAAAAAAAAAAAAAAAAAAAAAA=", capturedAt: Self.written,
            pixelWidth: 4032, pixelHeight: 3024)
        #expect(await library.image(for: pending, fill: cardCell) != nil)
        let asked = try #require(fake.imageSizes.last)
        let needed = max(
            cardCell.longSideToFill(sourceWidth: 4032, sourceHeight: 3024),
            cardCell.longSideToFill(sourceWidth: 3024, sourceHeight: 4032))
        #expect(asked == CGFloat(needed))
        #expect(asked < 1600 && asked >= 702)
    }

    /// Map pictures go, least recently used first, above the cache's cost; a tile that leaves during its wait asks
    /// Apple Maps nothing.
    @Test func mapCacheEvictsOverItsCost() async throws {
        let picture = TestPictures.image(width: 40, height: 30)
        let cost = ThumbnailStore.cost(of: picture)
        let snapshots = MapSnapshots(capacity: cost * 2) { _ in picture }
        func key(_ number: Int) -> MapSnapshots.Key {
            MapSnapshots.Key(
                point: GeoPoint(latitude: Double(number), longitude: 0), width: 40, height: 30, dark: false, scale: 1)
        }
        #expect(MapSnapshots.defaultCapacity == 32 * 1024 * 1024)
        snapshots.store(picture, for: key(1))
        snapshots.store(picture, for: key(2))
        #expect(snapshots.cached(key(1)) != nil)  // key 1 is now the most recently used
        snapshots.store(picture, for: key(3))
        #expect(snapshots.cached(key(2)) == nil)
        #expect(snapshots.cached(key(1)) != nil && snapshots.cached(key(3)) != nil)
        #expect(snapshots.totalCost == cost * 2)
        // A picture larger than the whole cache is not kept.
        let huge = MapSnapshots(capacity: cost - 1)
        huge.store(picture, for: key(1))
        #expect(huge.cached(key(1)) == nil && huge.totalCost == 0)

        // The wait before a snapshot: a cancel during it asks nothing.
        let calls = Counter()
        let delayed = MapSnapshots { _ in
            calls.increment()
            return picture
        }
        let leaving = Task { await delayed.snapshot(key(4), after: .milliseconds(150)) }
        leaving.cancel()
        #expect(await leaving.value == nil)
        #expect(calls.value == 0)
        #expect(await delayed.snapshot(key(4), after: .milliseconds(10)) != nil)
        #expect(calls.value == 1)
        #expect(MapTile.startDelay == .milliseconds(150))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// Holds a task until `open()`.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var hasWaiter: Bool { !waiters.isEmpty }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private struct TimelineOfflineAPI: JournalAPI {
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
