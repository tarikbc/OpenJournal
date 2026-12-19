import Foundation
import Observation
import OpenJournalCore

/// What Today's photos gives the editor: the photos and places the user picked, in the order picked, and the day the
/// sheet showed. Pending links (photos only on this iPhone) are already made, so the editor saves them as they are.
struct TodaySelection: Sendable, Equatable {
    var day: String
    var media: [MediaRef]
    var places: [Place]

    var isEmpty: Bool { media.isEmpty && places.isEmpty }
}

/// The state of the Today's photos sheet: one journal day's photos (Immich's, and those still only on this iPhone),
/// the places they were taken, and what the user picked.
///
/// A day runs from `EntryDay.dayEndsAtHour` to the same hour the next day, like an entry's day: a photo taken after
/// midnight belongs to the evening before. The list shows Immich's photos as soon as Immich answers, while the iPhone's
/// photos of the day are still being checked against Immich (`checking`). Picks stay when the day changes. Nothing
/// here logs asset ids or coordinates.
@MainActor @Observable
final class TodayPhotosModel {
    /// Where the sheet was opened.
    enum Purpose: Equatable, Sendable {
        /// From "+": the editor opens after it, also with nothing picked ("Skip").
        case newEntry
        /// From the editor: the picks are added to the open entry.
        case addToEntry
    }

    /// One photo or video of the day.
    struct Cell: Identifiable, Equatable, Sendable {
        let item: DayPhotos.Item
        /// When it was taken, as a wall time on this iPhone's clock (an Immich photo keeps the time where it was
        /// taken).
        let time: Date
        let type: MediaType
        /// Seconds, for a video.
        let duration: TimeInterval?
        let point: GeoPoint?

        var id: String { item.id }

        var isOnIPhone: Bool {
            if case .onIPhone = item { return true }
            return false
        }

        /// The link that shows an Immich cell's picture (`MediaImageView`); nil for a photo only on this iPhone.
        var immichRef: MediaRef? {
            guard case .immich(let asset) = item else { return nil }
            return MediaRef(link: .immich(assetId: asset.id), type: type)
        }
    }

    let purpose: Purpose
    /// The journal day when the sheet opened (`EntryDay.journalDay(for:)`).
    let today: String
    /// The latest day the switcher reaches: today (or the day it opened on, when later).
    let lastDay: String
    private(set) var day: String
    private(set) var cells: [Cell] = []
    /// True until the day's first list arrives.
    private(set) var isLoading = true
    /// The iPhone's photos are still being checked against Immich (the first visit of a day hashes them).
    private(set) var checking: DayPhotos.Checking?
    private(set) var access: LibraryAccess
    /// Immich could not be asked: only the iPhone's photos show.
    private(set) var immichOffline = false
    private(set) var places: [PhotoPlace] = []
    private(set) var isFindingPlaces = false
    /// The picked photos and videos, in the order picked (from any day the sheet showed).
    private(set) var selection: [Cell] = []
    /// The picked places, in the order picked.
    private(set) var chosenPlaces: [PhotoPlace] = []
    private(set) var isAdding = false
    /// Set by `close()`.
    @ObservationIgnored private var isClosed = false
    /// How many picked photos could not be read when adding (the sheet stays open).
    var addFailures = 0

    @ObservationIgnored let library: LibraryPhotos
    @ObservationIgnored private let immich: (any ImmichAssetSearch)?
    @ObservationIgnored private let placeNames: PlaceNames?
    @ObservationIgnored private let timeZone: TimeZone
    @ObservationIgnored private var placesTask: Task<Void, Never>?
    @ObservationIgnored private var lookedUpSpots: [PhotoPlaces.Spot]?

    init(
        day: String? = nil, purpose: Purpose = .newEntry, library: LibraryPhotos, immich: (any ImmichAssetSearch)?,
        placeNames: PlaceNames?, now: Date = Date(), timeZone: TimeZone = .current
    ) {
        let today = EntryDay.journalDay(for: now)
        let day = day.flatMap { EntryDay.date(from: $0) == nil ? nil : $0 } ?? today
        self.day = day
        self.today = today
        lastDay = max(day, today)
        self.purpose = purpose
        self.library = library
        self.immich = immich
        self.placeNames = placeNames
        self.timeZone = timeZone
        access = library.access()
    }

    // MARK: Loading

    /// Loads the shown day: asks for photo access the first time, then follows the list as it grows. Run it in a
    /// task keyed by the day: a day change cancels the old load.
    func load() async {
        let day = self.day
        if library.access() == .notDetermined {
            _ = await library.requestAccess()
            guard !Task.isCancelled, day == self.day else { return }
        }
        access = library.access()
        reset()
        let updates = library.dayPhotoUpdates(
            day, timeZone: timeZone, startHour: EntryDay.dayEndsAtHour, immich: immich)
        for await list in updates {
            guard !Task.isCancelled, day == self.day else { return }
            apply(list)
        }
    }

    private func reset() {
        placesTask?.cancel()
        placesTask = nil
        lookedUpSpots = nil
        cells = []
        places = []
        checking = nil
        immichOffline = false
        isLoading = true
        isFindingPlaces = false
    }

    private func apply(_ list: DayPhotos) {
        cells = list.items.compactMap(makeCell)
        access = list.access
        immichOffline = list.immichOffline
        checking = list.checking
        isLoading = false
        findPlaces()
    }

    private func makeCell(_ item: DayPhotos.Item) -> Cell? {
        switch item {
        case .immich(let asset):
            // Only an Immich id (a UUID) can become a link.
            guard ImmichMedia.isAssetId(asset.id) else { return nil }
            let type: MediaType = asset.type == .video ? .video : (asset.livePhotoVideoId == nil ? .photo : .livePhoto)
            return Cell(
                item: item, time: Self.wallTime(asset.localDateTime, timeZone: timeZone) ?? asset.fileCreatedAt, type: type,
                duration: asset.type == .video ? asset.duration.map { Double($0) / 1000 } : nil,
                point: GeoPoint(latitude: asset.latitude, longitude: asset.longitude))
        case .onIPhone(let asset):
            return Cell(
                item: item, time: asset.capturedAt, type: asset.type,
                duration: asset.type == .video ? asset.duration : nil, point: asset.location)
        }
    }

    /// Immich's local wall time ("2026-12-16T10:54:22.000Z": the `Z` is not UTC) on this iPhone's clock, so it shows
    /// as the time where the photo was taken.
    nonisolated static func wallTime(_ localDateTime: String, timeZone: TimeZone) -> Date? {
        let digits = localDateTime.split(whereSeparator: { !$0.isNumber }).prefix(6).compactMap { Int($0) }
        guard digits.count == 6 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(
            from: DateComponents(
                year: digits[0], month: digits[1], day: digits[2], hour: digits[3], minute: digits[4],
                second: digits[5]))
    }

    // MARK: Days

    var canGoForward: Bool { day < lastDay }

    func previousDay() { move(by: -1) }

    func nextDay() {
        guard canGoForward else { return }
        move(by: 1)
    }

    private func move(by days: Int) {
        guard let date = EntryDay.date(from: day) else { return }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        guard let moved = calendar.date(byAdding: .day, value: days, to: date) else { return }
        reset()
        day = EntryDay.string(from: moved)
    }

    var title: String { day == today ? "Today's photos" : "Photos" }

    // MARK: Picking

    func isSelected(_ cell: Cell) -> Bool { selection.contains { $0.id == cell.id } }

    func toggle(_ cell: Cell) {
        if let index = selection.firstIndex(where: { $0.id == cell.id }) {
            selection.remove(at: index)
        } else {
            selection.append(cell)
        }
    }

    func isChosen(_ place: PhotoPlace) -> Bool { chosenPlaces.contains { $0.id == place.id } }

    func toggle(_ place: PhotoPlace) {
        if let index = chosenPlaces.firstIndex(where: { $0.id == place.id }) {
            chosenPlaces.remove(at: index)
        } else {
            chosenPlaces.append(place)
        }
    }

    var hasPicks: Bool { !selection.isEmpty || !chosenPlaces.isEmpty }

    /// Add (or, from "+", Skip with nothing picked) can run.
    var canFinish: Bool { !isAdding && (hasPicks || purpose == .newEntry) }

    /// The sheet closed (Close, or any other way it went away): an Add that runs gives nothing, and no Add runs after
    /// it.
    func close() {
        isClosed = true
    }

    /// The picks as links and places, in the order picked. A photo only on this iPhone becomes a pending link (its
    /// SHA-1 may need the original from iCloud). Nil when a picked photo could not be read: `addFailures` says how
    /// many, and the picks stay. Nil too when the sheet closed (`close()`) before the end.
    func finish() async -> TodaySelection? {
        guard !isAdding, !isClosed else { return nil }
        isAdding = true
        defer { isAdding = false }
        var media: [MediaRef] = []
        var failures = 0
        for cell in selection {
            switch cell.item {
            case .immich(let asset):
                media.append(MediaRef(link: .immich(assetId: asset.id), type: cell.type))
            case .onIPhone(let asset):
                do {
                    media.append(MediaRef(link: .pending(try await library.pendingPhoto(for: asset)), type: asset.type))
                } catch {
                    failures += 1
                }
            }
            if Task.isCancelled || isClosed { return nil }
        }
        guard !isClosed else { return nil }
        guard failures == 0 else {
            addFailures = failures
            return nil
        }
        return TodaySelection(day: day, media: media, places: chosenPlaces.map(\.place))
    }

    // MARK: Places

    /// Looks up the places of the shown photos, one spot at a time, and shows each as it comes.
    private func findPlaces() {
        guard let placeNames else { return }
        let points = cells.compactMap { cell in cell.point.map { (point: $0, time: cell.time) } }
        let spots = PhotoPlaces.spots(points)
        guard spots != lookedUpSpots else { return }
        lookedUpSpots = spots
        placesTask?.cancel()
        let toLookUp = PhotoPlaces.toLookUp(spots)
        isFindingPlaces = !toLookUp.isEmpty
        if toLookUp.isEmpty { places = [] }
        placesTask = Task { [weak self] in
            var named: [(spot: PhotoPlaces.Spot, name: PlaceName)] = []
            for spot in toLookUp {
                let found = await placeNames.lookUp(spot.point)
                guard let self, !Task.isCancelled else { return }
                if case .named(let name) = found {
                    named.append((spot, name))
                    self.places = PhotoPlaces.places(named)
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.places = PhotoPlaces.places(named)
            self.isFindingPlaces = false
        }
    }

    // MARK: Texts

    /// "From Immich · 12 photos, 2 videos", with " · 1 on iPhone" for photos Immich does not have yet.
    var summary: String {
        if isLoading { return "Looking for photos…" }
        let onIPhone = cells.filter(\.isOnIPhone)
        if immichOffline { return "On this iPhone · " + Self.counts(onIPhone) }
        var text = "From Immich · " + Self.counts(cells.filter { !$0.isOnIPhone })
        if !onIPhone.isEmpty { text += " · \(onIPhone.count) on iPhone" }
        return text
    }

    /// "Add 3 photos and 1 place"; "Skip" when nothing is picked from "+".
    var finishTitle: String {
        guard hasPicks else { return purpose == .newEntry ? "Skip" : "Add" }
        let photos = selection.filter { $0.type != .video }.count
        let videos = selection.count - photos
        let parts = [
            photos > 0 ? Self.plural(photos, "photo") : nil,
            videos > 0 ? Self.plural(videos, "video") : nil,
            chosenPlaces.isEmpty ? nil : Self.plural(chosenPlaces.count, "place"),
        ].compactMap { $0 }
        return "Add " + Self.list(parts)
    }

    static func counts(_ cells: [Cell]) -> String {
        let videos = cells.filter { $0.type == .video }.count
        let photos = cells.count - videos
        switch (photos, videos) {
        case (0, 0): return "no photos"
        case (_, 0): return plural(photos, "photo")
        case (0, _): return plural(videos, "video")
        default: return plural(photos, "photo") + ", " + plural(videos, "video")
        }
    }

    static func plural(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    /// "a", "a and b", "a, b and c".
    static func list(_ parts: [String]) -> String {
        guard parts.count > 1 else { return parts.first ?? "" }
        return parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
    }
}

/// One sheet per model (`.sheet(item:)`).
extension TodayPhotosModel: Identifiable {}
