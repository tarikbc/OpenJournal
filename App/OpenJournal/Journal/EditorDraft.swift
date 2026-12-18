import Foundation
import Observation
import OpenJournalCore
import SwiftUI

/// The editor that is open, as the app sees it: the device lock saves it before it locks (N1), and the pending-link
/// resolver leaves its entry alone while it is open.
@MainActor
protocol OpenEditorDraft: AnyObject, Sendable {
    /// The entry this editor writes now: the open entry, a new entry's stable id, or the copy a conflict made.
    var entryID: UUID { get }
    /// Every entry id this editor holds as its base: the one it opened and the one it writes now.
    var editingIDs: Set<UUID> { get }
    /// Something to save when the app leaves the foreground or the iPhone locks: unsaved changes, and the entry is
    /// not blank (an entry emptied to be rewritten is not saved empty by itself).
    var hasChangesToKeep: Bool { get }
    func save() async throws
}

/// What adding photos from the system photo picker gave.
struct LibraryAddResult: Equatable, Sendable {
    /// Photos and videos added to the entry (a link already in the entry is not added again).
    var added = 0
    /// Picked items that could not be read: no access, not in the photos the app may see, or no original.
    var failed = 0
    /// OpenJournal has no access to the photo library.
    var noAccess = false
    /// OpenJournal sees only the photos the user chose.
    var limited = false
}

/// The state of one open editor. It keeps one stable entry id for a new entry, uses each saved entry as the next
/// `original`, and runs saves one at a time. It saves the draft when the app leaves the foreground, so a lock
/// that follows cannot lose the text. While text is not saved, the editor cannot be swiped away and Cancel asks
/// first (`hasUnsavedChanges`, `cancel()`). Nothing here logs entry text, identifiers or coordinates.
///
/// The day is a journal day (`EntryDay`), from any past day up to `latestDay`: never a day in the future. Media are
/// kept in order and found by their link (never by position); a photo-only or place-only entry is valid.
@MainActor @Observable
final class EditorDraft: OpenEditorDraft {
    var day: Date
    var title: String
    var text: String
    /// The photos and videos of the entry, in order: Immich links and pending links (photos still only on this
    /// iPhone). Saved inside the sealed entry.
    var media: [MediaRef]
    /// The places of the entry, in order. Their coordinates live only inside the sealed entry.
    var places: [Place]
    private(set) var isFinishing = false
    /// Photos and videos from the photo picker that are still being read (hashed, checked against Immich).
    private(set) var addingFromLibrary = 0
    /// The latest day the day picker offers: the journal day when the editor opened (or the entry's own day, when it
    /// is later). Later days are the future.
    let latestDay: String

    @ObservationIgnored private let repository: JournalRepository
    /// What the repository holds for this entry (the next `original`); nil until a new entry is first saved.
    /// Observed, so `hasUnsavedChanges` updates the view after a save.
    private var original: Entry?
    /// Fixed fields of a new entry, made once.
    @ObservationIgnored private let template: Entry
    @ObservationIgnored private var inFlight: Task<Void, Error>?
    /// Opaque drag payloads for the media row, made per link for this editor only.
    @ObservationIgnored private var dragTokens: [MediaLink: String] = [:]

    /// `entry` nil starts a new entry on `day` (the journal day of `now` when nil or not a day), with `media` and
    /// `places` (for example the picks of Today's photos). An open entry keeps its own day, media and places.
    init(
        repository: JournalRepository, entry: Entry?, now: Date = Date(), day: String? = nil,
        media: [MediaRef] = [], places: [Place] = []
    ) {
        self.repository = repository
        original = entry
        let newDay = day.flatMap { EntryDay.date(from: $0) == nil ? nil : $0 } ?? EntryDay.journalDay(for: now)
        template = entry ?? Entry(
            id: UUID(), day: newDay, timeZone: TimeZone.current.identifier,
            createdAt: now, updatedAt: now, body: "")
        self.day = EntryDay.date(from: template.day) ?? now
        latestDay = max(EntryDay.journalDay(for: now), template.day)
        title = entry?.title ?? ""
        text = entry?.body ?? ""
        self.media = entry?.media ?? []
        self.places = entry?.places ?? []
        if entry == nil { add(media: media, places: places) }
    }

    /// Adds photos and places after the ones already there, in their order. A link or a place name that is already
    /// in the entry is not added twice.
    func add(media newMedia: [MediaRef], places newPlaces: [Place]) {
        for ref in newMedia where !media.contains(where: { $0.link == ref.link }) {
            media.append(ref)
        }
        for place in newPlaces
        where !places.contains(where: { PhotoPlaces.nameKey($0.name) == PhotoPlaces.nameKey(place.name) }) {
            places.append(place)
        }
    }

    // MARK: Entry

    var entryID: UUID { original?.id ?? template.id }

    var editingIDs: Set<UUID> { [template.id, entryID] }

    // MARK: Day

    /// `latestDay` as a date (noon), for the day picker's range.
    var latestDate: Date { EntryDay.date(from: latestDay) ?? day }

    /// Sets the entry's day from the day picker. A day after `latestDay` becomes `latestDay`.
    func pickDay(_ date: Date) {
        let picked = min(EntryDay.string(from: date), latestDay)
        guard let noon = EntryDay.date(from: picked) else { return }
        day = noon
    }

    // MARK: Media

    func removeMedia(_ link: MediaLink) {
        media.removeAll { $0.link == link }
    }

    /// Moves the item with `link` to the place of the item with `target` (a drop on that item).
    func moveMedia(_ link: MediaLink, to target: MediaLink) {
        guard link != target, let from = media.firstIndex(where: { $0.link == link }),
            let to = media.firstIndex(where: { $0.link == target })
        else { return }
        let item = media.remove(at: from)
        media.insert(item, at: to)
    }

    /// Moves the item with `link` one place to the left (`step` -1) or to the right (+1).
    func moveMedia(_ link: MediaLink, by step: Int) {
        guard canMoveMedia(link, by: step), let from = media.firstIndex(where: { $0.link == link }) else { return }
        media.swapAt(from, from + step)
    }

    func canMoveMedia(_ link: MediaLink, by step: Int) -> Bool {
        guard let from = media.firstIndex(where: { $0.link == link }) else { return false }
        return media.indices.contains(from + step)
    }

    /// A drag payload for the item with `link`: a random token that means nothing outside this editor, so no asset id or
    /// photo identifier leaves the app in a drag.
    func dragToken(for link: MediaLink) -> String {
        if let token = dragTokens[link] { return token }
        let token = "openjournal-media-" + UUID().uuidString
        dragTokens[link] = token
        return token
    }

    func link(forDragToken token: String) -> MediaLink? {
        dragTokens.first { $0.value == token }?.key
    }

    /// Adds photos and videos picked in the system photo picker (`PhotosPicker` identifiers), in the order picked: an
    /// Immich link when Immich has the same file (SHA-1 of the original), else a pending link. Asks for photo access
    /// when it was never asked. Each one shows as soon as it is ready.
    func addFromLibrary(
        _ identifiers: [String], library: LibraryPhotos, immich: (any ImmichAssetSearch)?
    ) async -> LibraryAddResult {
        var result = LibraryAddResult()
        guard !identifiers.isEmpty else { return result }
        var access = library.access()
        if access == .notDetermined { access = await library.requestAccess() }
        guard access.canRead else {
            result.failed = identifiers.count
            result.noAccess = true
            return result
        }
        result.limited = access == .limited
        addingFromLibrary += identifiers.count
        for identifier in identifiers {
            defer { addingFromLibrary -= 1 }
            guard let asset = await library.asset(localIdentifier: identifier),
                let ref = try? await library.mediaRef(for: asset, immich: immich)
            else {
                result.failed += 1
                continue
            }
            let before = media.count
            add(media: [ref], places: [])
            result.added += media.count - before
        }
        return result
    }

    // MARK: Places

    func addPlace(_ place: Place) {
        add(media: [], places: [place])
    }

    func removePlace(_ place: Place) {
        places.removeAll { $0 == place }
    }

    // MARK: Text style

    /// Applies a Text style to the body at `selection` (the end of the text when nil) and returns the selection to show
    /// in the new text. The body stays plain Markdown (`MarkdownEditing`).
    func toggle(_ style: TextStyle, selection: Range<String.Index>?) -> Range<String.Index> {
        let offsets = selection.map { MarkdownEditing.offsets(of: $0, in: text) }
            ?? text.utf16.count..<text.utf16.count
        let styled = MarkdownEditing.toggle(style, in: text, selection: offsets)
        text = styled.text
        return MarkdownEditing.indices(of: styled.selection, in: text)
    }

    func isActive(_ style: TextStyle, selection: Range<String.Index>?) -> Bool {
        let offsets = selection.map { MarkdownEditing.offsets(of: $0, in: text) }
            ?? text.utf16.count..<text.utf16.count
        return MarkdownEditing.isActive(style, in: text, selection: offsets)
    }

    // MARK: Saving

    private var normalizedTitle: String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var isBlank: Bool {
        normalizedTitle == nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && media.isEmpty
            && places.isEmpty
    }

    /// Done is allowed: there is text, a photo or a place, and no save is finishing.
    var canFinish: Bool { !isFinishing && !isBlank }

    private func current() -> Entry {
        var entry = original ?? template
        let dayString = EntryDay.string(from: day)
        if entry.day != dayString { entry.day = dayString }
        entry.title = normalizedTitle
        entry.body = text
        entry.media = media
        entry.places = places
        return entry
    }

    /// Something is not saved yet: a new entry with text, photos or places, or an open entry that differs from what is
    /// stored. The sheet blocks the swipe down while this is true.
    var hasUnsavedChanges: Bool {
        guard let original else { return !isBlank }
        let now = current()
        return now.day != original.day || now.title != original.title || now.body != original.body
            || now.media != original.media || now.places != original.places
    }

    /// Saves when there is something new to keep. Waits for a save that is already running.
    func save() async throws {
        while let running = inFlight { _ = try? await running.value }
        guard hasUnsavedChanges else { return }
        let snapshot = current()
        let base = original
        let task = Task { @MainActor in
            defer { self.inFlight = nil }
            self.original = try await self.repository.save(snapshot, original: base)
        }
        inFlight = task
        try await task.value
    }

    enum FinishResult { case saved, ignored, failed }

    enum CancelResult { case close, askToDiscard }

    /// Cancel closes at once when nothing would be lost. Otherwise the editor asks "Discard changes?" first.
    func cancel() -> CancelResult { hasUnsavedChanges ? .askToDiscard : .close }

    /// Done: saves, and says whether the editor can close. A second call while one runs is `.ignored`.
    func finish() async -> FinishResult {
        guard !isFinishing else { return .ignored }
        isFinishing = true
        defer { isFinishing = false }
        do {
            try await save()
            return .saved
        } catch {
            return .failed
        }
    }

    var hasChangesToKeep: Bool { hasUnsavedChanges && !isBlank }

    /// Saves the draft when the app is not active, as a normal encrypted local edit. (The app does this for the open
    /// editor in `AppModel.scenePhase`, with background time from iOS.)
    func appPhaseChanged(_ phase: ScenePhase) async {
        guard phase != .active, hasChangesToKeep else { return }
        try? await save()
    }
}
