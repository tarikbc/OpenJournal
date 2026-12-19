import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The Places page (G2): every entry on one map, the year chips, the entries of a pin or a group of pins, the progress
/// and "no place" lines, and the map's annotation changes. Points stay in memory; the lock drops the photo pins.
@MainActor
struct PlacesModelTests {
    private let praiaPoint = north(P, 50_000)
    private var casa: Place {
        Place(name: "Casa", latitude: P.latitude, longitude: P.longitude, source: .search)
    }
    private var praia: Place {
        Place(name: "Praia", latitude: praiaPoint.latitude, longitude: praiaPoint.longitude, source: .search)
    }

    /// A loaded repository holding `entries`, and the saved entries.
    private func journal(_ entries: [Entry]) async throws -> (TestJournal, [Entry]) {
        let journal = try TestJournal()
        try await journal.repository.load()
        var saved: [Entry] = []
        for entry in entries { saved.append(try await journal.repository.save(entry, original: nil)) }
        return (journal, saved)
    }

    private func asset(_ n: Int, on day: String = "2026-12-01", point: GeoPoint? = nil) -> ImmichAsset {
        ImmichFixtures.asset(n, on: day, point: point)
    }

    private func pin(_ id: String, entry: UUID = UUID(), name: String? = "Casa", point: GeoPoint? = nil) -> MapPin {
        MapPin(
            id: id, entryID: entry, day: "2026-12-01", point: point ?? P, name: name,
            kind: name == nil ? .photo : .place, photoCount: name == nil ? 1 : 0)
    }

    @Test func bottomLines() async throws {
        let (journal, _) = try await journal([
            mapEntry("2026-12-01", places: [casa]),
            mapEntry("2026-12-02", places: [praia]),
            // No place: its photo has a position in Immich.
            mapEntry("2026-12-03", photos: [1]),
            // Nothing: no photo, or a photo with no position.
            mapEntry("2026-12-04"),
            mapEntry("2026-12-05", photos: [2]),
        ])
        defer { journal.cleanUp() }
        let source = FakePositionSource(assets: [asset(1, point: north(P, 5_000)), asset(2)])
        let model = PlacesModel(repository: journal.repository, positions: PhotoPositions(source: source))

        // Before the photo read: the entry places only.
        #expect(model.pins.count == 2)
        #expect(model.unplacedLine == "3 entries have no place.")

        await model.appear()
        #expect(model.pins.count == 3)
        #expect(model.pins.filter { $0.kind == .photo }.map(\.point) == [north(P, 5_000)])
        #expect(model.unplacedLine == "2 entries have no place.")
        #expect(PlacesModel.unplacedText(1) == "1 entry has no place.")
        #expect(PlacesModel.unplacedText(0) == "Every entry has a place.")
        #expect(PlacesModel.unplacedText(12) == "12 entries have no place.")
    }

    @Test func progressLine() async throws {
        // 300 entries with a photo and no place, over 30 days.
        let start = CalendarDay("2026-11-01")!
        let entries = (0..<300).map { mapEntry(start.adding(days: $0 % 30).text, photos: [$0 + 1]) }
        let (journal, _) = try await journal(entries)
        defer { journal.cleanUp() }
        let gate = TestGate()
        let positions = PhotoPositions(source: FakePositionSource(gate: gate))
        let model = PlacesModel(repository: journal.repository, positions: positions)
        #expect(model.progressLine == nil)

        let appear = Task { await model.appear() }
        #expect(await eventually { model.progressLine == "Finding photo places… 0 of 300" })
        #expect(PlacesModel.progressText(done: 120, total: 300) == "Finding photo places… 120 of 300")

        gate.open()
        await appear.value
        #expect(positions.state == .finished)
        #expect(model.progressLine == nil)
        #expect(model.immichLine == nil)
    }

    /// The map's framing waits for this page's photo read, not for the store's state: the store may already hold
    /// points (an entry read before) and be idle when the page opens, before the page's read starts.
    @Test func photoReadIsPendingUntilThePageReadEnds() async throws {
        let (journal, saved) = try await journal([
            mapEntry("2026-12-01", photos: [1]),
            mapEntry("2026-12-02", photos: [2]),
        ])
        defer { journal.cleanUp() }
        let gate = TestGate()
        let source = FakePositionSource(
            assets: [asset(1, point: P), asset(2, on: "2026-12-02", point: praiaPoint)], gates: [aid(2): gate])
        let positions = PhotoPositions(source: source)
        // An entry was read before: its point is in the store, which is idle now.
        await positions.load(saved.filter { $0.day == "2026-12-01" })
        #expect(positions.positions.count == 1)

        let model = PlacesModel(repository: journal.repository, positions: positions)
        #expect(model.isReadingPhotos)
        let appear = Task { await model.appear() }
        #expect(await eventually { source.idCalls.contains(aid(2)) })
        #expect(model.isReadingPhotos)
        gate.open()
        await appear.value
        #expect(!model.isReadingPhotos)
        #expect(positions.positions.count == 2)

        // No Immich: the read ends at once.
        let offline = PlacesModel(repository: journal.repository, positions: PhotoPositions(source: nil))
        #expect(offline.isReadingPhotos)
        await offline.appear()
        #expect(!offline.isReadingPhotos)
    }

    @Test func offlineShowsEntryPlaces() async throws {
        let (journal, saved) = try await journal([
            mapEntry("2026-12-01", places: [casa]),
            mapEntry("2026-12-02", photos: [1]),
        ])
        defer { journal.cleanUp() }
        let source = FakePositionSource(
            assets: [asset(1, point: north(P, 5_000))], failure: URLError(.notConnectedToInternet))
        let model = PlacesModel(repository: journal.repository, positions: PhotoPositions(source: source))
        #expect(model.immichLine == nil)

        await model.appear()
        #expect(model.immichLine == "Photo places need Immich. The map shows the places saved in entries.")
        #expect(PlacesModel.immichText == "Photo places need Immich. The map shows the places saved in entries.")
        #expect(model.pins.map(\.kind) == [.place])
        #expect(model.pins.map(\.entryID) == [saved[0].id])
        #expect(model.progressLine == nil)
        #expect(model.unplacedLine == "1 entry has no place.")

        // No Immich at all (no address or key): the same line.
        let none = PlacesModel(repository: journal.repository, positions: PhotoPositions(source: nil))
        await none.appear()
        #expect(none.immichLine == PlacesModel.immichText)
        #expect(none.pins.map(\.kind) == [.place])
    }

    @Test func yearChipFilters() async throws {
        let (journal, saved) = try await journal([
            mapEntry("2026-12-01", places: [casa]),
            mapEntry("2026-03-01"),
            mapEntry("2025-06-01", places: [praia]),
            mapEntry("2025-02-01"),
            mapEntry("2025-01-01"),
        ])
        defer { journal.cleanUp() }
        // A conflict copy of 2024 is not on the map: no 2024 chip (Q16).
        var copy = mapEntry("2024-05-01", places: [casa])
        copy.conflictOf = saved[0].id
        try await journal.repository.save(copy, original: nil)
        let model = PlacesModel(repository: journal.repository, positions: PhotoPositions(source: nil))

        #expect(model.years == [2026, 2025])
        #expect(model.year == nil)
        #expect(model.pins.count == 2)
        #expect(model.unplacedLine == "3 entries have no place.")

        model.year = 2025
        #expect(model.pins.map(\.entryID) == [saved[2].id])
        #expect(model.unplacedLine == "2 entries have no place.")

        model.year = 2026
        #expect(model.pins.map(\.entryID) == [saved[0].id])
        #expect(model.unplacedLine == "1 entry has no place.")

        model.year = nil
        #expect(model.pins.count == 2)
        #expect(model.unplacedLine == "3 entries have no place.")
    }

    /// A chosen year whose last entry goes (deleted, or moved to another year) turns off: All shows. Another change
    /// keeps it.
    @Test func goneYearTurnsOff() async throws {
        let (journal, saved) = try await journal([
            mapEntry("2026-12-01", places: [casa]),
            mapEntry("2025-06-01", places: [praia]),
            mapEntry("2024-03-01", places: [praia]),
        ])
        defer { journal.cleanUp() }
        let model = PlacesModel(repository: journal.repository, positions: PhotoPositions(source: nil))
        model.year = 2025

        try await journal.repository.delete(saved[2])
        model.yearsChanged(to: model.years)
        #expect(model.years == [2026, 2025])
        #expect(model.year == 2025)

        try await journal.repository.delete(saved[1])
        model.yearsChanged(to: model.years)
        #expect(model.years == [2026])
        #expect(model.year == nil)
        #expect(model.pins.map(\.entryID) == [saved[0].id])
    }

    @Test func entriesNewestFirst() async throws {
        let (journal, saved) = try await journal([
            mapEntry("2026-11-01", places: [casa]),
            mapEntry("2026-12-01", places: [casa]),
        ])
        defer { journal.cleanUp() }
        let (old, new) = (saved[0], saved[1])
        let model = PlacesModel(repository: journal.repository, positions: PhotoPositions(source: nil))

        // The repository's order (journal day, newest first); an unknown id is left out.
        #expect(model.entries(for: [old.id, new.id, UUID()]) == [new, old])
        #expect(model.entries(for: []).isEmpty)

        #expect(model.selection == nil)
        model.select([old.id, old.id, new.id])
        #expect(model.selection?.entryIDs == [old.id, new.id])
        // Every tap is a new sheet.
        let first = model.selection?.id
        model.select([old.id])
        #expect(model.selection?.entryIDs == [old.id])
        #expect(model.selection?.id != first)
        // Nothing to show: no sheet.
        model.select([])
        #expect(model.selection == nil)
    }

    @Test func focusOpensItsGroup() async throws {
        let (journal, saved) = try await journal([mapEntry("2026-12-01", places: [casa])])
        defer { journal.cleanUp() }
        let a = saved[0].id
        let focus = PlacesFocus(center: P, entryIDs: [a])
        let model = PlacesModel(repository: journal.repository, positions: PhotoPositions(source: nil), focus: focus)
        #expect(model.focus == focus)
        #expect(model.selection?.entryIDs == [a])
        #expect(PlacesModel.focusMeters == 2_000)

        // No focus: no sheet at first.
        let plain = PlacesModel(repository: journal.repository, positions: PhotoPositions(source: nil))
        #expect(plain.focus == nil)
        #expect(plain.selection == nil)
    }

    @Test func annotationDiff() {
        let x = pin("x")
        let y = pin("y")
        let z = pin("z")
        let diff = PlacesMapView.diff(shown: ["x": x, "y": y], pins: [y, z])
        #expect(diff.add == [z])
        #expect(diff.remove == ["x"])

        // Nothing changed: nothing to add or remove.
        let same = PlacesMapView.diff(shown: ["x": x, "y": y], pins: [x, y])
        #expect(same.add.isEmpty)
        #expect(same.remove.isEmpty)

        // The same id with another name or point (an edited entry, a late photo position): removed, then added.
        let renamed = pin("y", entry: y.entryID, name: "Casa nova")
        let moved = pin("x", entry: x.entryID, point: north(P, 300))
        let changed = PlacesMapView.diff(shown: ["x": x, "y": y], pins: [moved, renamed, z])
        #expect(changed.add == [moved, renamed, z])
        #expect(changed.remove == ["x", "y"])

        // The entries of a group of pins: each entry once, in pin order.
        let e1 = UUID()
        let e2 = UUID()
        let ids = PlacesMapView.entryIDs(of: [pin("p1", entry: e1), pin("p2", entry: e1), pin("p3", entry: e2)])
        #expect(ids == [e1, e2])
    }

    /// The map frames itself once: on the focus, or on the pins when one is an entry's place. With photo pins only
    /// (no entry has a place), the first frame is on the first photo pins, and the map frames again on every pin when
    /// the photo read ends, unless the user moved the map before.
    @Test func framingWaitsForPhotoPlaces() {
        // A focus or a place pin: framed at once, never again.
        var focused = PlacesFraming()
        let focusSteps = [
            focused.shouldFrame(hasFocus: true, kinds: [], isReading: true),
            focused.shouldFrame(hasFocus: true, kinds: [.place], isReading: false),
        ]
        #expect(focusSteps == [true, false])
        var places = PlacesFraming()
        let placeSteps = [
            places.shouldFrame(hasFocus: false, kinds: [], isReading: true),
            places.shouldFrame(hasFocus: false, kinds: [.photo, .place], isReading: true),
            places.shouldFrame(hasFocus: false, kinds: [.photo, .place, .photo], isReading: false),
        ]
        #expect(placeSteps == [false, true, false])

        // Photo pins only: framed on the first ones, then once more at the end of the read.
        var photos = PlacesFraming()
        let photoSteps = [
            photos.shouldFrame(hasFocus: false, kinds: [.photo], isReading: true),
            photos.shouldFrame(hasFocus: false, kinds: [.photo, .photo], isReading: true),
            photos.shouldFrame(hasFocus: false, kinds: [.photo, .photo, .photo], isReading: false),
            photos.shouldFrame(hasFocus: false, kinds: [.photo, .photo, .photo], isReading: false),
        ]
        #expect(photoSteps == [true, false, true, false])

        // The user moved the map: the end of the read does not move it.
        var moved = PlacesFraming()
        let first = moved.shouldFrame(hasFocus: false, kinds: [.photo], isReading: true)
        moved.userMoved()
        let atEnd = moved.shouldFrame(hasFocus: false, kinds: [.photo, .photo], isReading: false)
        #expect(first && !atEnd)

        // No pin shows when the read ends (a year chip, deleted entries): no frame then, and none later.
        var empty = PlacesFraming()
        let emptySteps = [
            empty.shouldFrame(hasFocus: false, kinds: [.photo], isReading: true),
            empty.shouldFrame(hasFocus: false, kinds: [], isReading: false),
            empty.shouldFrame(hasFocus: false, kinds: [.photo], isReading: false),
        ]
        #expect(emptySteps == [true, false, false])

        // Photo pins and no read running: one frame only.
        var done = PlacesFraming()
        let doneSteps = [
            done.shouldFrame(hasFocus: false, kinds: [.photo], isReading: false),
            done.shouldFrame(hasFocus: false, kinds: [.photo, .photo], isReading: false),
        ]
        #expect(doneSteps == [true, false])
    }

    /// VoiceOver: a group of pins says how many places and photo locations it holds, and pins and groups say what a
    /// tap does.
    @Test func groupLabels() {
        #expect(PlacesMapView.groupLabel([.place]) == "1 place")
        #expect(PlacesMapView.groupLabel([.place, .place, .place]) == "3 places")
        #expect(PlacesMapView.groupLabel([.photo, .photo]) == "2 photo locations")
        #expect(PlacesMapView.groupLabel([.photo]) == "1 photo location")
        #expect(PlacesMapView.groupLabel([.place, .photo, .place]) == "2 places and 1 photo location")
        #expect(PlacesMapView.groupLabel([.place, .photo, .photo]) == "1 place and 2 photo locations")
        #expect(PlacesMapView.pinHint == "Shows its entries.")
        #expect(PlacesMapView.groupHint == "Shows their entries.")
    }

    /// The lock: the store is cleared and the repository closed. The page that still holds them shows no photo pin,
    /// no place, and starts no read.
    @Test func lockDropsPhotoPins() async throws {
        let (journal, saved) = try await journal([
            mapEntry("2026-12-01", places: [casa]),
            mapEntry("2026-12-02", photos: [1]),
        ])
        defer { journal.cleanUp() }
        let source = FakePositionSource(assets: [asset(1, point: north(P, 5_000))])
        let positions = PhotoPositions(source: source)
        let model = PlacesModel(repository: journal.repository, positions: positions)
        await model.appear()
        #expect(model.pins.map(\.kind) == [.photo, .place])
        #expect(source.idCalls == [aid(1)])

        positions.clear()
        #expect(model.pins.map(\.kind) == [.place])
        #expect(model.pins.map(\.entryID) == [saved[0].id])
        #expect(model.unplacedLine == "1 entry has no place.")
        #expect(model.progressLine == nil)
        #expect(model.immichLine == nil)
        await model.appear()
        #expect(source.idCalls == [aid(1)])
        #expect(model.pins.map(\.kind) == [.place])

        journal.repository.close()
        #expect(model.pins.isEmpty)
        #expect(model.years.isEmpty)
        #expect(model.entries(for: saved.map(\.id)).isEmpty)
    }
}
