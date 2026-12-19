import Foundation
import Observation
import OpenJournalCore

/// The entries of a pin or of a group of pins that the Places page shows in a sheet. Each tap makes a new selection
/// (a new `id`), so the same pin opens its sheet again.
struct PlaceSelection: Identifiable, Equatable {
    let id: UUID
    /// Each entry once, in the order of the pins.
    let entryIDs: [UUID]
}

/// The Places page (G2): every entry of the journal on one map. An entry's pins are its places; an entry with no place
/// gets pins where its Immich photos were taken (`PhotoPositions`), once Immich answers. Year chips filter the pins and
/// the "no place" line.
///
/// Nothing here is stored: the pins, the years and the lines are read from the repository's entries and the store's
/// points on each read, so the lock (which closes the repository and clears the store) leaves nothing to show, also
/// on a page that still holds this model. Points and names stay in memory; nothing here logs or saves them.
@MainActor @Observable
final class PlacesModel {
    /// The side of the region around a focus, in meters.
    static let focusMeters = 2_000.0
    static let immichText = "Photo places need Immich. The map shows the places saved in entries."

    /// The year chip that is on; nil: All.
    var year: Int?
    /// The entries sheet; nil when closed.
    var selection: PlaceSelection?
    /// Where the page opened, when it opened on a place.
    let focus: PlacesFocus?
    /// Set when `appear()`'s read ended (not when it was cancelled).
    private(set) var photoReadDone = false

    @ObservationIgnored private let repository: JournalRepository
    @ObservationIgnored private let positions: PhotoPositions

    init(repository: JournalRepository, positions: PhotoPositions, focus: PlacesFocus? = nil) {
        self.repository = repository
        self.positions = positions
        self.focus = focus
        selection = focus.flatMap { Self.selection(of: $0.entryIDs) }
    }

    /// The years of the map's entries (no conflict copy), newest first.
    var years: [Int] {
        EntrySearch.years(in: repository.entries.filter { $0.conflictOf == nil })
    }

    /// The pins of the chosen year: the entries' places, and their photo spots once read.
    var pins: [MapPin] {
        JournalMap.pins(for: repository.entries, positions: positions.positions, year: year)
    }

    /// This page's photo read has not ended yet (the store may hold points from before and be idle). The map frames
    /// once more when it ends (`PlacesFraming`). It changes once, not with the read's progress.
    var isReadingPhotos: Bool {
        !photoReadDone
    }

    /// "Finding photo places… 120 of 300" while the store reads; nil otherwise.
    var progressLine: String? {
        guard case .loading(let done, let total) = positions.state else { return nil }
        return Self.progressText(done: done, total: total)
    }

    /// The Immich line when the store could not read (no Immich, offline, a refused key); nil otherwise.
    var immichLine: String? {
        positions.state == .unavailable ? Self.immichText : nil
    }

    /// The entries of the chosen year with no pin.
    var unplacedLine: String {
        Self.unplacedText(JournalMap.unplacedCount(in: repository.entries, positions: positions.positions, year: year))
    }

    /// The map's years changed (an entry was deleted, moved or synced): a chosen year that no entry has any more turns
    /// off, and All shows.
    func yearsChanged(to years: [Int]) {
        if let year, !years.contains(year) { self.year = nil }
    }

    /// Reads the photo positions of the entries with no place that the store has not read yet. Cancelling the page's
    /// task stops the read and keeps what it finished.
    func appear() async {
        await positions.load(repository.entries)
        if !Task.isCancelled { photoReadDone = true }
    }

    /// Opens the sheet of these entries (each once); nothing for none.
    func select(_ entryIDs: [UUID]) {
        selection = Self.selection(of: entryIDs)
    }

    /// The entries with these ids, in the repository's order (journal day, newest first). Ids that are gone are left
    /// out.
    func entries(for ids: [UUID]) -> [Entry] {
        let wanted = Set(ids)
        return repository.entries.filter { wanted.contains($0.id) }
    }

    /// "1 entry has no place.", "3 entries have no place.", "Every entry has a place."
    static func unplacedText(_ count: Int) -> String {
        switch count {
        case 0: "Every entry has a place."
        case 1: "1 entry has no place."
        default: "\(count) entries have no place."
        }
    }

    static func progressText(done: Int, total: Int) -> String {
        "Finding photo places… \(done) of \(total)"
    }

    private static func selection(of entryIDs: [UUID]) -> PlaceSelection? {
        var seen: Set<UUID> = []
        let unique = entryIDs.filter { seen.insert($0).inserted }
        return unique.isEmpty ? nil : PlaceSelection(id: UUID(), entryIDs: unique)
    }
}
