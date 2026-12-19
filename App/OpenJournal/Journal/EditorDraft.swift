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
    /// The journal day the editor writes ("yyyy-MM-dd").
    var journalDay: String { get }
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
/// first (`hasUnsavedChanges`, `cancel()`). Discard (`discard()`) also undoes what those saves stored while the
/// editor was open. Nothing here logs entry text, identifiers or coordinates.
///
/// A new entry starts with its day as its title (`EntryDay.defaultTitle`): it follows the day picker until the user
/// types another title, and alone it is nothing to keep (Done is off, Cancel closes, nothing saves it). A starting
/// title (the weekly review's) is the same: unchanged, it is nothing to keep.
///
/// The text is the entry's Markdown (`RichMarkdown`). A new entry's text starts as its starting body: the default
/// template's (Topics: one empty bullet), or one empty bullet. Text of only empty bullets is nothing to keep, and
/// neither is the starting body while it is unchanged. While a new entry is blank, a template from the editor's
/// Template menu replaces the starting body (`applyTemplate`). The editor writes the text only after an edit by the
/// user, so an opened entry that is closed without an edit is never saved again. Empty bullets at the end of the text
/// (a list left open) are not saved.
///
/// The day is a journal day (`EntryDay`), from any past day up to `latestDay`: never a day in the future. Media are
/// kept in order, and the editor removes and moves them by position: an entry can hold the same link twice (from an
/// older version or another device), and each stays its own item. A photo-only, place-only or extras-only entry is
/// valid.
@MainActor @Observable
final class EditorDraft: OpenEditorDraft {
    var day: Date
    /// `day` as a journal day ("yyyy-MM-dd").
    var journalDay: String { EntryDay.string(from: day) }
    var title: String
    var text: String
    /// The photos and videos of the entry, in order: Immich links and pending links (photos still only on this
    /// iPhone). Saved inside the sealed entry.
    var media: [MediaRef]
    /// The places of the entry, in order. Their coordinates live only inside the sealed entry.
    var places: [Place]
    /// The details of the entry, in order: Apple Journal's from the import, and the "Your day" items the user tapped.
    /// Saved inside the sealed entry.
    var extras: [Extra]
    private(set) var isFinishing = false
    /// Discard ran: nothing saves this draft any more.
    private(set) var isDiscarded = false
    /// Photos and videos from the photo picker that are still being read (hashed, checked against Immich). Done waits
    /// for them, so they are in the save.
    private(set) var addingFromLibrary = 0
    /// The latest day the day picker offers: the journal day when the editor opened (or the entry's own day, when it
    /// is later). Later days are the future.
    let latestDay: String

    @ObservationIgnored private let repository: JournalRepository
    /// The language of the default title (`EntryDay.defaultTitle`): the iPhone's, or a test's.
    @ObservationIgnored private let locale: Locale
    /// What the repository holds for this entry (the next `original`); nil until a new entry is first saved.
    /// Observed, so `hasUnsavedChanges` updates the view after a save.
    private var original: Entry?
    /// The entry as it was when the editor opened; nil for a new entry. Discard puts it back.
    @ObservationIgnored private let opened: Entry?
    /// Fixed fields of a new entry, made once.
    @ObservationIgnored private let template: Entry
    /// A new entry's starting body (a template's, or one empty bullet): unchanged, it is nothing to keep. Nil for an
    /// opened entry.
    private var startingBody: String?
    /// A new entry's starting title (the weekly review's): unchanged, it is nothing to keep, like the day's default.
    /// Nil without one and for an opened entry.
    @ObservationIgnored private let startingTitle: String?
    @ObservationIgnored private var inFlight: Task<Void, Error>?
    /// Done, waiting for `addingFromLibrary` to reach 0.
    @ObservationIgnored private var addWaiters: [CheckedContinuation<Void, Never>] = []
    /// The start of this editor's drag payloads for the media row: random, so a payload means nothing elsewhere.
    @ObservationIgnored private let dragPrefix = "openjournal-media-\(UUID().uuidString)-"

    /// `entry` nil starts a new entry on `day` (the journal day of `now` when nil or not a day), titled `title` or
    /// else with that day (`EntryDay.defaultTitle`), with `body` (the default template's) or else one empty bullet as
    /// its text, and with `media` and `places` (for example the picks of Today's photos). The starting body and the
    /// starting title alone are still blank. An open entry keeps its own day, title, text, media, places and extras
    /// (`body` and `title` are not used).
    init(
        repository: JournalRepository, entry: Entry?, now: Date = Date(), day: String? = nil,
        media: [MediaRef] = [], places: [Place] = [], locale: Locale = .current, body: String? = nil,
        title: String? = nil
    ) {
        self.repository = repository
        self.locale = locale
        original = entry
        opened = entry
        let newDay = day.flatMap { EntryDay.date(from: $0) == nil ? nil : $0 } ?? EntryDay.journalDay(for: now)
        template = entry ?? Entry(
            id: UUID(), day: newDay, timeZone: TimeZone.current.identifier,
            createdAt: now, updatedAt: now, body: "")
        self.day = EntryDay.date(from: template.day) ?? now
        latestDay = max(EntryDay.journalDay(for: now), template.day)
        self.title =
            entry.map { $0.title ?? "" } ?? title ?? EntryDay.defaultTitle(for: template.day, locale: locale) ?? ""
        startingTitle = entry == nil ? title : nil
        let starting = entry == nil ? body ?? RichMarkdown.emptyBullet : nil
        startingBody = starting
        text = entry?.body ?? starting ?? RichMarkdown.emptyBullet
        self.media = entry?.media ?? []
        self.places = entry?.places ?? []
        extras = entry?.extras ?? []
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

    /// Sets the entry's day from the day picker. A day after `latestDay` becomes `latestDay`. A title that is still
    /// the old day's default becomes the new day's (`EntryDay.movedTitle`); a new entry's empty title too.
    func pickDay(_ date: Date) {
        let picked = min(EntryDay.string(from: date), latestDay)
        guard let noon = EntryDay.date(from: picked) else { return }
        let before = EntryDay.string(from: day)
        day = noon
        let moved = EntryDay.movedTitle(title, from: before, to: picked, fillsEmpty: opened == nil, locale: locale)
        if moved != title { title = moved }
    }

    // MARK: Media

    /// Removes the item at `index` only (the same link elsewhere in the entry stays).
    func removeMedia(at index: Int) {
        guard media.indices.contains(index) else { return }
        media.remove(at: index)
    }

    /// Moves the item at `from` to the place of the item at `to` (a drop on that item).
    func moveMedia(from: Int, to: Int) {
        guard from != to, media.indices.contains(from), media.indices.contains(to) else { return }
        let item = media.remove(at: from)
        media.insert(item, at: to)
    }

    /// Moves the item at `index` one place to the left (`step` -1) or to the right (+1).
    func moveMedia(at index: Int, by step: Int) {
        guard canMoveMedia(at: index, by: step) else { return }
        media.swapAt(index, index + step)
    }

    func canMoveMedia(at index: Int, by step: Int) -> Bool {
        media.indices.contains(index) && media.indices.contains(index + step)
    }

    /// A drag payload for the item at `index`: this editor's random prefix and the position, so no asset id or photo
    /// identifier leaves the app in a drag.
    func dragToken(forMediaAt index: Int) -> String {
        dragPrefix + String(index)
    }

    /// The position a drag payload of this editor names, when there is an item there.
    func mediaIndex(forDragToken token: String) -> Int? {
        guard token.hasPrefix(dragPrefix), let index = Int(token.dropFirst(dragPrefix.count)),
            media.indices.contains(index)
        else { return nil }
        return index
    }

    /// Adds photos and videos picked in the system photo picker (`PhotosPicker` identifiers), in the order picked: an
    /// Immich link when Immich has the same file (SHA-1 of the original), else a pending link. Asks for photo access
    /// when it was never asked. All picks are hashed first, then Immich is asked once for all of them
    /// (`LibraryPhotos.mediaRefs`); they show together. Done that is tapped meanwhile waits for them.
    func addFromLibrary(
        _ identifiers: [String], library: LibraryPhotos, immich: (any ImmichAssetSearch)?
    ) async -> LibraryAddResult {
        var result = LibraryAddResult()
        guard !identifiers.isEmpty else { return result }
        addingFromLibrary += identifiers.count
        defer { endAdding(identifiers.count) }
        var access = library.access()
        if access == .notDetermined { access = await library.requestAccess() }
        guard access.canRead else {
            result.failed = identifiers.count
            result.noAccess = true
            return result
        }
        result.limited = access == .limited
        var assets: [LibraryAsset] = []
        for identifier in identifiers {
            if let asset = await library.asset(localIdentifier: identifier) {
                assets.append(asset)
            } else {
                result.failed += 1
            }
        }
        for ref in await library.mediaRefs(for: assets, immich: immich) {
            guard let ref else {
                result.failed += 1
                continue
            }
            let before = media.count
            add(media: [ref], places: [])
            result.added += media.count - before
        }
        return result
    }

    private func endAdding(_ count: Int) {
        addingFromLibrary -= count
        guard addingFromLibrary == 0 else { return }
        let waiters = addWaiters
        addWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// Returns once no photo from the photo picker is being added.
    private func addsFinished() async {
        while addingFromLibrary > 0 {
            await withCheckedContinuation { addWaiters.append($0) }
        }
    }

    // MARK: Places

    func addPlace(_ place: Place) {
        add(media: [], places: [place])
    }

    func removePlace(_ place: Place) {
        places.removeAll { $0 == place }
    }

    // MARK: Your day

    /// The "Your day" card's tap on an item: adds it to the extras, or removes it when it is there
    /// (`DayItems.toggled`). A tap on the Health mood that takes the mood sheet's check-in out of the entry also drops
    /// its write (`moodToWrite`).
    func toggle(_ item: DayItem) {
        extras = DayItems.toggled(item, in: extras)
        if let moodToWrite, !extras.contains(moodToWrite.extra) { self.moodToWrite = nil }
    }

    func isAdded(_ item: DayItem) -> Bool {
        DayItems.isAdded(item, in: extras)
    }

    /// The card's tap on a place of the day's photos: adds it (as `addPlace`), or, when the entry has a place with the
    /// same name, removes every place with that name.
    func togglePlace(_ place: PhotoPlace) {
        if hasPlace(place) {
            places.removeAll { PhotoPlaces.nameKey($0.name) == place.id }
        } else {
            addPlace(place.place)
        }
    }

    /// The entry has a place with the same name (case, accents and outer spaces ignored).
    func hasPlace(_ place: PhotoPlace) -> Bool {
        places.contains { PhotoPlaces.nameKey($0.name) == place.id }
    }

    /// The card's prompt as a plain line at the end of the text (`RichMarkdown.appendingPrompt`). The editor reloads
    /// its text view from `text`, with the cursor at the end.
    func insertPrompt(_ prompt: String) {
        text = RichMarkdown.appendingPrompt(prompt, to: text)
    }

    /// A workout or an event as a bullet at the end of the text (`RichMarkdown.appendingBullet`).
    func insertBullet(_ bullet: String) {
        text = RichMarkdown.appendingBullet(bullet, to: text)
    }

    // MARK: Mood

    /// The entry's mood: its first `mood` extra, read as a check-in (`MoodCheckIn.parse`). Nil without one. While that
    /// extra is the check-in saved in the mood sheet in this editor (`moodToWrite`), it is that check-in, so the sheet
    /// opens again on the valence picked there (the text has only the words: "Calm" alone reads as Pleasant).
    var mood: MoodCheckIn? {
        guard let extra = extras.first(where: { $0.kind == Self.moodKind }) else { return nil }
        if let moodToWrite, moodToWrite.extra == extra { return moodToWrite }
        return MoodCheckIn.parse(extra.text)
    }

    /// The check-in that Done writes to Apple Health when the user allows it (`EditorServices.finish`): the last one
    /// saved in the mood sheet in this editor. Nil until then, after "Remove mood", and when a tap on the card's
    /// Health mood took it out of the entry: an entry's own mood and Health's mood are never written.
    private(set) var moodToWrite: MoodCheckIn?

    /// The mood sheet's Save: the check-in replaces the entry's first `mood` extra, or goes at the end. Other mood
    /// extras (an import with two) stay.
    func setMood(_ checkIn: MoodCheckIn) {
        let extra = checkIn.extra
        if let index = extras.firstIndex(where: { $0.kind == Self.moodKind }) {
            extras[index] = extra
        } else {
            extras.append(extra)
        }
        moodToWrite = checkIn
    }

    /// The mood sheet's "Remove mood": removes the entry's first `mood` extra. Nothing goes to Apple Health.
    func removeMood() {
        if let index = extras.firstIndex(where: { $0.kind == Self.moodKind }) { extras.remove(at: index) }
        moodToWrite = nil
    }

    /// Done saved the entry: the check-in to write, once (a second Done writes nothing more).
    func takeMoodToWrite() -> MoodCheckIn? {
        defer { moodToWrite = nil }
        return moodToWrite
    }

    private static let moodKind = "mood"

    /// The text Apple's on-device model reads to suggest a mood for the entry as it is now (`MoodSuggestionText`): the
    /// title unless it is the day's default, and the text. Nil when there is too little to read.
    var moodSuggestionText: String? {
        MoodSuggestionText.text(of: current()) { [locale] entry in
            EntryDay.isDefaultTitle(entry.title, of: entry.day, locale: locale)
        }
    }

    /// The entry as the repository holds it after this editor's last save (Done's, for the Done line), or as it was
    /// opened. Nil for a new entry that was never saved.
    var savedEntry: Entry? { original }

    // MARK: Templates

    /// The editor's Template menu shows: the entry is new and blank (`isBlank`), with no starting title (the weekly
    /// review's body is its own).
    var canApplyTemplate: Bool { opened == nil && startingTitle == nil && isBlank }

    /// The Template menu's choice: `template`'s body becomes the text and the starting body (so it alone is still
    /// nothing to keep). The title keeps the day's default. Only while `canApplyTemplate`; else nothing changes. The
    /// editor reloads its text view from `text`.
    func applyTemplate(_ template: JournalTemplate) {
        guard canApplyTemplate else { return }
        startingBody = template.body
        text = template.body
    }

    // MARK: Saving

    private var normalizedTitle: String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Nothing the user wrote or added: a title that is still the day's default or the starting title, empty bullets
    /// and an unchanged starting body do not count.
    private var isBlank: Bool {
        isTextBlank && media.isEmpty && places.isEmpty && extras.isEmpty && isTitleUntouched
    }

    /// The title is still the day's default, or the starting title as it was (spaces around it do not count).
    private var isTitleUntouched: Bool {
        if let startingTitle,
            title.trimmingCharacters(in: .whitespacesAndNewlines)
                == startingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        {
            return true
        }
        return EntryDay.isDefaultTitle(title, of: EntryDay.string(from: day), locale: locale)
    }

    /// The text holds nothing written: only empty bullets, or a new entry's starting body as it was.
    var isTextBlank: Bool {
        RichMarkdown.isBlank(text) || text == startingBody
    }

    /// Done is allowed: there is text, a typed title, a photo, a place or an extra (or photos are being added), and no
    /// save is finishing.
    var canFinish: Bool { !isFinishing && (!isBlank || addingFromLibrary > 0) }

    /// Done was tapped and waits for photos that are still being added.
    var isWaitingForPhotos: Bool { isFinishing && addingFromLibrary > 0 }

    private func current() -> Entry {
        var entry = original ?? template
        let dayString = EntryDay.string(from: day)
        if entry.day != dayString { entry.day = dayString }
        entry.title = normalizedTitle
        entry.body = bodyToStore
        entry.media = media
        entry.places = places
        entry.extras = extras
        return entry
    }

    /// The text to store: without the empty bullets at its end. The text of an opened entry that the user did not change
    /// is stored as it is. A new entry's template text that the user did not change is stored as "": an entry with only
    /// a photo, a place or a mood keeps no template headings. The weekly review's body (with a starting title) is its
    /// own text and is stored.
    private var bodyToStore: String {
        if let opened, text == opened.body { return text }
        if opened == nil, startingTitle == nil, let startingBody, text == startingBody { return "" }
        return RichMarkdown.droppingTrailingEmptyBullets(text)
    }

    /// Something is not saved yet: a new entry with text, photos, places or extras, or an open entry that differs from
    /// what is stored. The sheet blocks the swipe down while this is true.
    var hasUnsavedChanges: Bool {
        guard let original else { return !isBlank }
        let now = current()
        return now.day != original.day || now.title != original.title || now.body != original.body
            || now.media != original.media || now.places != original.places || now.extras != original.extras
    }

    /// Saves when there is something new to keep. Waits for a save that is already running. A discarded draft never
    /// saves.
    func save() async throws {
        while let running = inFlight { _ = try? await running.value }
        guard !isDiscarded, hasUnsavedChanges else { return }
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

    /// Cancel closes at once only when nothing would be lost or kept without a choice. It asks "Discard changes?"
    /// first for unsaved changes, for an entry this editor saved while it was open (Cancel would keep it), and for
    /// photos still being added (Cancel would drop them).
    /// Closing would lose something or keep it without a choice: unsaved changes, an entry this editor saved while it
    /// was open, or photos still being added. Cancel then asks, and the sheet cannot be swiped down.
    var asksBeforeClosing: Bool {
        hasUnsavedChanges || savedWhileOpen || addingFromLibrary > 0
    }

    func cancel() -> CancelResult {
        asksBeforeClosing ? .askToDiscard : .close
    }

    /// This editor stored the entry while it was open (the saves when the app left the foreground, for example for a
    /// permission prompt). Discard undoes them too.
    var savedWhileOpen: Bool { original != opened }

    enum DiscardResult { case discarded, kept }

    /// Discard (after Cancel): drops the changes and what this editor stored while it was open. A new entry, or the
    /// copy a save made, that only this editor stored is deleted; an entry it changed goes back to the version it
    /// opened. Both go through the repository with what this editor stored as the shown entry, so neither happens when
    /// the stored entry changed since (another device's edit was pulled): that version is kept (`.kept`). Nothing
    /// saves this draft afterwards.
    func discard() async -> DiscardResult {
        isDiscarded = true
        while let running = inFlight { _ = try? await running.value }
        guard let stored = original, stored != opened else { return .discarded }
        do {
            if let opened, stored.id == opened.id {
                try await repository.replace(stored, with: opened)
            } else {
                try await repository.delete(stored)
            }
            return .discarded
        } catch {
            return .kept
        }
    }

    /// Done: runs `first` (the voice panel's stop, so its last phrase is in the text), waits for photos that are still
    /// being added from the photo picker, saves, and says whether the editor can close. A second call while one runs
    /// (also while `first` runs) is `.ignored`; so is a draft left with nothing to keep (every photo being added
    /// failed), so the editor stays open.
    func finish(after first: () async -> Void = {}) async -> FinishResult {
        guard !isFinishing else { return .ignored }
        isFinishing = true
        defer { isFinishing = false }
        await first()
        await addsFinished()
        guard !isDiscarded, !isBlank else { return .ignored }
        do {
            try await save()
            return .saved
        } catch {
            return .failed
        }
    }

    var hasChangesToKeep: Bool { !isDiscarded && hasUnsavedChanges && !isBlank }

    /// Saves the draft when the app is not active, as a normal encrypted local edit. (The app does this for the open
    /// editor in `AppModel.scenePhase`, with background time from iOS.)
    func appPhaseChanged(_ phase: ScenePhase) async {
        guard phase != .active, hasChangesToKeep else { return }
        try? await save()
    }
}
