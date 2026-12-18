import Foundation
import Observation
import OpenJournalCore
import SwiftUI

/// The state of one open editor. It keeps one stable entry id for a new entry, uses each saved entry as the next
/// `original`, and runs saves one at a time. It saves the draft when the app leaves the foreground, so a lock
/// that follows cannot lose the text. While text is not saved, the editor cannot be swiped away and Cancel asks
/// first (`hasUnsavedChanges`, `cancel()`). Nothing here logs entry text.
@MainActor @Observable
final class EditorDraft {
    var day: Date
    var title: String
    var text: String
    /// The photos and videos of the entry, in order: Immich links and pending links (photos still only on this
    /// iPhone). Saved inside the sealed entry.
    var media: [MediaRef]
    /// The places of the entry, in order. Their coordinates live only inside the sealed entry.
    var places: [Place]
    private(set) var isFinishing = false

    @ObservationIgnored private let repository: JournalRepository
    /// What the repository holds for this entry (the next `original`); nil until a new entry is first saved.
    /// Observed, so `hasUnsavedChanges` updates the view after a save.
    private var original: Entry?
    /// Fixed fields of a new entry, made once.
    @ObservationIgnored private let template: Entry
    @ObservationIgnored private var inFlight: Task<Void, Error>?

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

    /// Saves the draft when the app is not active, as a normal encrypted local edit.
    func appPhaseChanged(_ phase: ScenePhase) async {
        guard phase != .active, !isBlank else { return }
        try? await save()
    }
}
