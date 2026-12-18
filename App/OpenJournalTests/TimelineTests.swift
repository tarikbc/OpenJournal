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
            library: library, mediaSession: immich.session)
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
                    isUnsynced: repository.unsyncedIDs.contains(entry.id), edit: {}, delete: {})
            }
        }
        .frame(width: 390)
        .environment(\.mediaLoader, media)
        .environment(\.pendingPhotoLoader, library)
        .environment(\.mapSnapshots, model.mapSnapshots)
        let image = try #require(ImageRenderer(content: timeline).uiImage)
        #expect(image.size.width > 0)
        let reading = EntryView(entryID: saved[0].id, repository: repository, edit: { _ in }, deleted: {})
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
        let model = AppModel(vault: vault, config: config, storeDirectory: folder.url, makeAPI: { _, _ in api })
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
        let model = AppModel(vault: vault, config: config, storeDirectory: folder.url, makeAPI: { _, _ in api })
        await model.unlock()
        model.mapSnapshots.store(TestPictures.image(), for: key)
        #expect(model.mapSnapshots.cached(key) != nil)
        model.lockNow()
        #expect(model.mapSnapshots.cached(key) == nil)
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
