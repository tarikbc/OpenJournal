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
    private(set) var isFinishing = false

    @ObservationIgnored private let repository: JournalRepository
    /// What the repository holds for this entry (the next `original`); nil until a new entry is first saved.
    /// Observed, so `hasUnsavedChanges` updates the view after a save.
    private var original: Entry?
    /// Fixed fields of a new entry, made once.
    @ObservationIgnored private let template: Entry
    @ObservationIgnored private var inFlight: Task<Void, Error>?

    init(repository: JournalRepository, entry: Entry?, now: Date = Date()) {
        self.repository = repository
        original = entry
        template = entry ?? Entry(
            id: UUID(), day: EntryDay.journalDay(for: now), timeZone: TimeZone.current.identifier,
            createdAt: now, updatedAt: now, body: "")
        day = EntryDay.date(from: template.day) ?? now
        title = entry?.title ?? ""
        text = entry?.body ?? ""
    }

    private var normalizedTitle: String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var isBlank: Bool {
        normalizedTitle == nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Done is allowed: there is text and no save is finishing.
    var canFinish: Bool { !isFinishing && !isBlank }

    private func current() -> Entry {
        var entry = original ?? template
        let dayString = EntryDay.string(from: day)
        if entry.day != dayString { entry.day = dayString }
        entry.title = normalizedTitle
        entry.body = text
        return entry
    }

    /// Something typed is not saved yet: a new entry with text, or an open entry that differs from what is stored.
    /// The sheet blocks the swipe down while this is true.
    var hasUnsavedChanges: Bool {
        guard let original else { return !isBlank }
        let now = current()
        return now.day != original.day || now.title != original.title || now.body != original.body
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
