import Foundation
import Observation
import OpenJournalCore

/// "Suggest moods" (Stats › Moods and Settings › Journal): a mood for each past entry that has none, from Apple's
/// on-device model (`MoodInferring`), one entry at a time.
///
/// A run reads the shown entries at `start()`: the candidates are the entries with no mood, not conflict copies, with
/// text worth reading, newest journal day first (`MoodBackfill.candidates`). For each one: an entry open in the editor
/// is skipped; the model reads its text (`MoodSuggestionText`); a sure answer (high or medium confidence) is saved at once, the
/// low ones go to the review list (Accept, Change, Skip). Every save is `JournalRepository.replace(_:with:)` over the
/// entry as listed, with the mood extra and nothing else added: an entry changed since the list (here or on another
/// device), deleted, unreadable or open in the editor is skipped, never overwritten. A model error (guardrail, language,
/// context window, any other) skips its entry and the run goes on; the error is never kept, logged or shown, because it
/// can hold the entry's text. The progress counts every candidate. After every wait the run checks that it is still the
/// current one (a Stop, the lock or a new Start ends it): nothing more is asked, listed or saved after that.
///
/// The answers the run saved go to the "Saved automatically" list (`autoSaved`): each holds the entry as the run
/// saved it. Keep takes the row away; Change stores the mood sheet's check-in in place of the run's mood extra; Undo
/// takes away that mood extra and nothing else. Both build on the entry as the run saved it, through
/// `JournalRepository.replace(_:with:)`: an entry changed since, deleted or open in the editor is never written, and its
/// row says so, then goes. The reading sheet reads the entry as the journal holds it now (`entry(_:)`) and offers its
/// buttons only while it is still as listed (`isUnchanged`).
///
/// Stop keeps the run: the review list, the saved list, the counts and the ids of the entries it is done with (`done`:
/// read, listed or skipped). Start after Stop goes on with the candidates not in `done`; Start after a run that ended is a new run. The
/// candidates still to read (`queue`) go at Stop, at the end and at the lock.
///
/// While a run is active and its page shows (`pageAppeared()`, `pageDisappeared()`), the screen does not lock by itself
/// (`keepAwake`), so the journal stays open; that ends when the page goes (the run goes on), with the run, at Stop and
/// at the lock, and comes back when the page shows again while the run still runs. The review list, the saved list, the
/// counts and every answer live in memory only: nothing here writes to disk or UserDefaults, logs, or writes to Apple
/// Health. The app makes this model at unlock; the lock calls `clear()` and drops it, so a page that still holds it
/// shows nothing (`isCleared` closes its sheets), and nothing more is read, asked or saved.
@MainActor @Observable
final class MoodSuggestionRun {
    enum State: Equatable {
        /// No run yet (and after the lock).
        case idle
        /// Apple Intelligence cannot run now: how to make it possible (`MoodInferenceAvailability.message`).
        case unavailable(String)
        /// `done` of `total` candidates read (after Stop, Start goes on and counts the ones read before).
        case running(done: Int, total: Int)
        /// Stop: entries saved, rows to check, candidates not read yet. Start goes on with those. The counts follow the
        /// review list's Accept, Change and Skip.
        case stopped(saved: Int, review: Int, left: Int)
        /// The run ended: entries saved, rows to check, entries skipped. The counts follow the review list's Accept,
        /// Change and Skip.
        case finished(saved: Int, review: Int, skipped: Int)
        /// A new run found no candidate: every entry with text worth reading has a mood.
        case nothingToRead
    }

    /// A suggestion to check: the entry as listed (its saves build on exactly this), its day and title for the row,
    /// and the proposed mood.
    struct ReviewItem: Identifiable {
        /// The entry's id.
        let id: UUID
        /// The entry's journal day ("yyyy-MM-dd").
        let day: String
        /// The entry's title; nil when it has none or it is the day's default title.
        let title: String?
        let suggestion: MoodSuggestion
        let shown: Entry
    }

    /// A sure answer the run saved: the entry as the run saved it (Undo and Change build on exactly this), its day and
    /// title for the row, and the mood the run added (the last extra of `saved`).
    struct SavedItem: Identifiable {
        /// The entry's id.
        let id: UUID
        /// The entry's journal day ("yyyy-MM-dd").
        let day: String
        /// The entry's title; nil when it has none or it is the day's default title.
        let title: String?
        let checkIn: MoodCheckIn
        let saved: Entry
    }

    private(set) var state: State = .idle
    private(set) var review: [ReviewItem] = []
    /// "Saved automatically": the entries this run saved without review, in the order saved.
    private(set) var autoSaved: [SavedItem] = []
    /// Rows whose save was refused (the entry changed since the list, was deleted, or is open in the editor): the row
    /// says so ("Changed since. Skipped." on the review list) for `noteTime`, then goes. On both lists.
    private(set) var changedSince: Set<UUID> = []
    /// The lock cleared the run: the page closes its sheets and shows nothing more.
    private(set) var isCleared = false

    /// The open journal; nil after `clear()`.
    @ObservationIgnored private(set) var repository: JournalRepository?
    @ObservationIgnored private let inferrer: any MoodInferring
    @ObservationIgnored private let isOpenInEditor: @MainActor (UUID) -> Bool
    @ObservationIgnored private let hasDefaultTitle: (Entry) -> Bool
    @ObservationIgnored private let keepAwake: @MainActor (Bool) -> Void
    /// Called after saves (the app syncs them).
    @ObservationIgnored private let saved: @MainActor () -> Void
    @ObservationIgnored private let noteTime: Duration
    /// The run that reads the candidates, while it runs (tests wait for it).
    @ObservationIgnored private(set) var runTask: Task<Void, Never>?
    /// Bumped by each Start, Stop and `clear()`: only the run of the current generation asks, lists or saves.
    @ObservationIgnored private var generation = 0
    /// Bumped by each new run (not by a Start that goes on after Stop) and `clear()`: the counts, `done` and the review
    /// list belong to one run.
    @ObservationIgnored private var listGeneration = 0
    @ObservationIgnored private var isAwake = false
    /// The suggestions pages that show now: the screen stays awake only while one shows a run.
    @ObservationIgnored private var shownPages = 0
    @ObservationIgnored private var savedCount = 0
    @ObservationIgnored private var skippedCount = 0
    /// The ids of the candidates this run is done with: read (saved, listed, skipped after the answer) or skipped before
    /// the model. A Start after Stop leaves them out; the user's Skip is one of them (it was listed).
    @ObservationIgnored private var done: Set<UUID> = []
    /// All the candidates of this run, the ones done before a Stop included.
    @ObservationIgnored private var total = 0
    /// The candidates still to read, while the run is active: emptied at Stop, at the end and at the lock, also while
    /// the model still works on one.
    @ObservationIgnored private(set) var queue: [Entry] = []
    /// Rows with a save running: a second tap does nothing.
    @ObservationIgnored private var saving: Set<UUID> = []
    /// The run saved entries that no sync was started for yet (`syncSaves()`).
    @ObservationIgnored private var unsynced = false

    /// `isOpenInEditor`: the editor has that entry open now. `hasDefaultTitle`: the entry's title is its day's default
    /// title (not read). `keepAwake`: true keeps the screen from locking by itself, false lets it lock again.
    /// `saved`: entries were saved. `noteTime`: how long a refused row says so.
    init(
        repository: JournalRepository, inferrer: any MoodInferring,
        isOpenInEditor: @escaping @MainActor (UUID) -> Bool, hasDefaultTitle: @escaping (Entry) -> Bool,
        keepAwake: @escaping @MainActor (Bool) -> Void, saved: @escaping @MainActor () -> Void = {},
        noteTime: Duration = .seconds(3)
    ) {
        self.repository = repository
        self.inferrer = inferrer
        self.isOpenInEditor = isOpenInEditor
        self.hasDefaultTitle = hasDefaultTitle
        self.keepAwake = keepAwake
        self.saved = saved
        self.noteTime = noteTime
    }

    var isRunning: Bool {
        if case .running = state { true } else { false }
    }

    /// The suggestions page shows: while a run is active, the screen does not lock by itself.
    func pageAppeared() {
        shownPages += 1
        updateAwake()
    }

    /// The suggestions page went: the screen may lock by itself again; the run goes on.
    func pageDisappeared() {
        shownPages = max(shownPages - 1, 0)
        updateAwake()
    }

    /// The page opened, or the app came back: whether Apple Intelligence can run now. Before a run it shows how to
    /// turn it on, or the start again; a run and its result stay as they are. Nothing after `clear()`.
    func refreshAvailability() {
        guard repository != nil else { return }
        switch state {
        case .idle, .unavailable:
            state = inferrer.availability().message.map { .unavailable($0) } ?? .idle
        case .running, .stopped, .finished, .nothingToRead:
            break
        }
    }

    /// After Stop: goes on with the candidates not done yet, with the same review list and counts. Otherwise a new run
    /// over the entries as they are now: a new review list replaces the old one. With Apple Intelligence unavailable it
    /// only says how to turn it on. Nothing while a run is active, and nothing after `clear()`.
    func start() {
        guard let repository, !repository.isClosed, !isRunning else { return }
        if let message = inferrer.availability().message {
            state = .unavailable(message)
            return
        }
        generation += 1
        let goesOn = if case .stopped = state { true } else { false }
        if !goesOn {
            listGeneration += 1
            review = []
            autoSaved = []
            changedSince = []
            saving = []
            savedCount = 0
            skippedCount = 0
            done = []
        }
        let candidates = MoodBackfill.candidates(repository.entries, hasDefaultTitle: hasDefaultTitle)
            .filter { !done.contains($0.id) }
        guard !candidates.isEmpty else {
            if goesOn { showFinished() } else { state = .nothingToRead }
            return
        }
        total = done.count + candidates.count
        queue = candidates
        state = .running(done: done.count, total: total)
        updateAwake()
        let mine = generation
        runTask = Task { [weak self] in
            await self?.run(in: repository, generation: mine)
        }
    }

    /// Stop: the run ends at once and its result so far shows; Start goes on from there. The answer the model is
    /// working on is dropped, and its entry counts as not read. The entries saved so far start a sync (`saved`).
    func cancel() {
        guard isRunning else { return }
        generation += 1
        runTask?.cancel()
        runTask = nil
        queue = []
        setAwake(false)
        showStopped()
        syncSaves()
    }

    /// Accept: the suggestion is saved over the entry as listed.
    func accept(_ item: ReviewItem) async {
        await save(item, checkIn: item.suggestion.checkIn)
    }

    /// Change: the check-in from the mood sheet is saved over the entry as listed.
    func change(_ item: ReviewItem, to checkIn: MoodCheckIn) async {
        await save(item, checkIn: checkIn)
    }

    /// Skip: the row goes, and the entry stays as it is.
    func skip(_ item: ReviewItem) {
        guard isListed(item), !saving.contains(item.id) else { return }
        review.removeAll { $0.id == item.id }
        skippedCount += 1
        updateResult()
    }

    /// The journal locked: the run stops at once, the review list, the saved list and the counts go, the screen may lock
    /// again, and nothing is read, asked or saved from now on.
    func clear() {
        generation += 1
        listGeneration += 1
        runTask?.cancel()
        runTask = nil
        repository = nil
        isCleared = true
        review = []
        autoSaved = []
        changedSince = []
        saving = []
        savedCount = 0
        skippedCount = 0
        done = []
        total = 0
        queue = []
        // The lock stops every sync: none starts here.
        unsynced = false
        state = .idle
        setAwake(false)
    }

    // MARK: The run

    /// Reads `queue` one entry at a time while this run is the current one.
    private func run(in repository: JournalRepository, generation mine: Int) async {
        while isCurrent(mine), !queue.isEmpty {
            let entry = queue.removeFirst()
            await suggest(for: entry, in: repository, generation: mine)
            guard isCurrent(mine) else { return }
            state = .running(done: done.count, total: total)
        }
        guard isCurrent(mine) else { return }
        runTask = nil
        queue = []
        setAwake(false)
        showFinished()
        syncSaves()
    }

    /// One candidate: skipped, listed, or saved. It is done (`done`) once skipped or answered; an answer that comes after
    /// Stop is dropped, and the entry stays not read.
    private func suggest(for entry: Entry, in repository: JournalRepository, generation mine: Int) async {
        // An entry open in the editor is left alone: a save here would make the editor's next save a copy.
        guard !isOpenInEditor(entry.id), let text = MoodSuggestionText.text(of: entry, hasDefaultTitle: hasDefaultTitle)
        else {
            done.insert(entry.id)
            skippedCount += 1
            return
        }
        let suggestion: MoodSuggestion
        do {
            suggestion = try await inferrer.suggest(for: text)
        } catch {
            // The error itself is dropped: it can hold the entry's text.
            if isCurrent(mine) {
                done.insert(entry.id)
                skippedCount += 1
            }
            return
        }
        guard isCurrent(mine) else { return }
        done.insert(entry.id)
        if MoodBackfill.needsReview(suggestion) {
            review.append(
                ReviewItem(
                    id: entry.id, day: entry.day, title: title(of: entry), suggestion: suggestion, shown: entry))
            return
        }
        // Checked again right before the save: the editor may have opened the entry while the model read it.
        guard !isOpenInEditor(entry.id), let updated = MoodBackfill.applying(suggestion, to: entry) else {
            skippedCount += 1
            return
        }
        let list = listGeneration
        var stored: Entry?
        do {
            stored = try await repository.replace(entry, with: updated)
        } catch {
            // Changed since the list, deleted, unreadable, or the journal locked.
            stored = nil
        }
        // The lock came in meanwhile: nothing more.
        guard self.repository != nil else { return }
        // A save that ended after Stop still counts for this run's result (not after a new run).
        if list == listGeneration {
            if let stored {
                savedCount += 1
                autoSaved.append(
                    SavedItem(
                        id: entry.id, day: entry.day, title: title(of: entry), checkIn: suggestion.checkIn,
                        saved: stored))
            } else {
                skippedCount += 1
            }
            updateResult()
        }
        guard stored != nil else { return }
        unsynced = true
        // Stopped meanwhile: Stop's sync came before this save, so it starts its own.
        if !isCurrent(mine) { syncSaves() }
    }

    /// The run's saves not synced yet go to the server: `saved` starts a sync. At the end of a run and at Stop, never at
    /// the lock.
    private func syncSaves() {
        guard unsynced else { return }
        unsynced = false
        saved()
    }

    // MARK: The review list

    private func save(_ item: ReviewItem, checkIn: MoodCheckIn) async {
        guard let repository, isListed(item), !saving.contains(item.id) else { return }
        saving.insert(item.id)
        let list = listGeneration
        var refused = isOpenInEditor(item.id)
        if !refused,
            let updated = MoodBackfill.applying(
                MoodSuggestion(checkIn: checkIn, confidence: item.suggestion.confidence), to: item.shown)
        {
            do {
                try await repository.replace(item.shown, with: updated)
            } catch {
                refused = true
            }
        } else {
            refused = true
        }
        // The lock or a new Start came in meanwhile: this list is gone.
        guard self.repository != nil, list == listGeneration else { return }
        saving.remove(item.id)
        if refused {
            changedSince.insert(item.id)
            skippedCount += 1
            removeLater(item.id, list: list)
        } else {
            review.removeAll { $0.id == item.id }
            savedCount += 1
            saved()
        }
        updateResult()
    }

    /// In the review list as listed, and not refused already.
    private func isListed(_ item: ReviewItem) -> Bool {
        !changedSince.contains(item.id) && review.contains { $0.id == item.id && $0.shown == item.shown }
    }

    /// A refused row goes after `noteTime`, from either list. The wait holds only the row's id, never the entry.
    private func removeLater(_ id: UUID, list: Int) {
        let noteTime = noteTime
        Task { [weak self] in
            try? await Task.sleep(for: noteTime)
            guard let self, self.listGeneration == list, self.changedSince.contains(id) else { return }
            self.changedSince.remove(id)
            self.review.removeAll { $0.id == id }
            self.autoSaved.removeAll { $0.id == id }
        }
    }

    // MARK: The reading sheet

    /// The entry as the journal holds it now: what the reading sheet shows. Nil when it was deleted, and after the lock.
    func entry(_ id: UUID) -> Entry? {
        repository?.entries.first { $0.id == id }
    }

    /// The row is still listed, no save of it runs, and its entry is still exactly as listed: the reading sheet offers
    /// Accept, Change and Skip. False when the entry changed since the list (here or on another device) or was deleted:
    /// a save would be refused.
    func isUnchanged(_ item: ReviewItem) -> Bool {
        isListed(item) && !saving.contains(item.id) && entry(item.id) == item.shown
    }

    /// The row is still listed, no write of it runs, and its entry is still exactly as the run saved it: the reading
    /// sheet offers Keep, Change and Undo.
    func isUnchanged(_ item: SavedItem) -> Bool {
        isListed(item) && !saving.contains(item.id) && entry(item.id) == item.saved
    }

    /// The reading sheet found the entry changed since the list (or deleted): the row is refused as its save would be.
    /// It says so, then goes, and counts as skipped; the entry stays as it is. Nothing for a row that is not listed, or
    /// whose entry is still as listed.
    func noteChanged(_ item: ReviewItem) {
        guard isListed(item), !saving.contains(item.id), entry(item.id) != item.shown else { return }
        changedSince.insert(item.id)
        skippedCount += 1
        removeLater(item.id, list: listGeneration)
        updateResult()
    }

    /// The reading sheet found the entry changed since the run saved it (or deleted): the row says so, then goes. Nothing
    /// is written.
    func noteChanged(_ item: SavedItem) {
        guard isListed(item), !saving.contains(item.id), entry(item.id) != item.saved else { return }
        changedSince.insert(item.id)
        removeLater(item.id, list: listGeneration)
    }

    // MARK: Saved automatically

    /// Keep: the row goes, and the entry keeps the run's mood.
    func keep(_ item: SavedItem) {
        guard isListed(item), !saving.contains(item.id) else { return }
        autoSaved.removeAll { $0.id == item.id }
    }

    /// Undo: the mood extra this run added goes, and nothing else changes. The entry counts as skipped, not saved.
    func undo(_ item: SavedItem) async {
        guard await rewrite(item, with: Self.removingMood(item.checkIn, from: item.saved)) else { return }
        savedCount = max(savedCount - 1, 0)
        skippedCount += 1
        updateResult()
    }

    /// Change: the check-in from the mood sheet takes the place of the run's mood extra.
    func change(_ item: SavedItem, to checkIn: MoodCheckIn) async {
        _ = await rewrite(item, with: Self.replacingMood(item.checkIn, with: checkIn, in: item.saved))
    }

    /// In the saved list as the run saved it, and not refused already.
    private func isListed(_ item: SavedItem) -> Bool {
        !changedSince.contains(item.id) && autoSaved.contains { $0.id == item.id && $0.saved == item.saved }
    }

    /// Stores `updated` over the entry as the run saved it; true when stored (the row goes, and a sync starts). A write
    /// that is refused (the entry changed since, was deleted or is open in the editor, or `updated` is nil) changes
    /// nothing: the row says so, then goes. False also after the lock or a new run.
    private func rewrite(_ item: SavedItem, with updated: Entry?) async -> Bool {
        guard let repository, isListed(item), !saving.contains(item.id) else { return false }
        saving.insert(item.id)
        let list = listGeneration
        var refused = isOpenInEditor(item.id)
        if !refused, let updated {
            do {
                try await repository.replace(item.saved, with: updated)
            } catch {
                refused = true
            }
        } else {
            refused = true
        }
        // The lock or a new Start came in meanwhile: this list is gone.
        guard self.repository != nil, list == listGeneration else { return false }
        saving.remove(item.id)
        if refused {
            changedSince.insert(item.id)
            removeLater(item.id, list: list)
            return false
        }
        autoSaved.removeAll { $0.id == item.id }
        saved()
        return true
    }

    /// `entry` without the mood extra the run added (its last extra); every other extra and field stays. Nil when its
    /// last extra is not that mood.
    nonisolated static func removingMood(_ added: MoodCheckIn, from entry: Entry) -> Entry? {
        guard entry.extras.last == added.extra else { return nil }
        var result = entry
        result.extras.removeLast()
        return result
    }

    /// `entry` with `checkIn`'s mood extra in place of the one the run added (its last extra); every other extra and
    /// field stays. Nil when its last extra is not that mood.
    nonisolated static func replacingMood(_ added: MoodCheckIn, with checkIn: MoodCheckIn, in entry: Entry) -> Entry? {
        guard entry.extras.last == added.extra else { return nil }
        var result = entry
        result.extras[result.extras.count - 1] = checkIn.extra
        return result
    }

    // MARK: Helpers

    private func isCurrent(_ mine: Int) -> Bool {
        generation == mine && !Task.isCancelled && repository?.isClosed == false
    }

    /// The entry's title for its row: nil when it has none or it is the day's default title.
    private func title(of entry: Entry) -> String? {
        guard !hasDefaultTitle(entry), let title = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines),
            !title.isEmpty
        else { return nil }
        return title
    }

    private func showFinished() {
        state = .finished(saved: savedCount, review: review.count - changedSince.count, skipped: skippedCount)
    }

    private func showStopped() {
        state = .stopped(saved: savedCount, review: review.count - changedSince.count, left: max(total - done.count, 0))
    }

    /// A stopped or finished run's counts follow the review list.
    private func updateResult() {
        switch state {
        case .stopped: showStopped()
        case .finished: showFinished()
        case .idle, .unavailable, .running, .nothingToRead: break
        }
    }

    /// Awake while a run is active and its page shows.
    private func updateAwake() {
        setAwake(isRunning && shownPages > 0)
    }

    private func setAwake(_ on: Bool) {
        guard on != isAwake else { return }
        isAwake = on
        keepAwake(on)
    }
}

/// The words of the "Suggest moods" page, the mood sheet's suggestion and the Done line.
enum MoodSuggestionsCopy {
    static let title = "Suggest moods"
    static let intro =
        "OpenJournal reads entries with no mood on this iPhone and suggests one. Most are saved; you check the unclear ones. Nothing leaves this iPhone."
    static let changedSince = "Changed since. Skipped."
    /// The reading sheet (and a row of the saved list) when the entry changed after the suggestion.
    static let changedAfter = "This entry changed after the suggestion."
    /// The review row's button that opens the reading sheet.
    static let read = "Read"
    static let toCheck = "To check"
    static let savedAutomatically = "Saved automatically"
    /// The reading sheet's caption of a review row's mood.
    static let suggestedMood = "Suggested mood"
    static let keep = "Keep"
    static let undo = "Undo"
    /// The mood sheet while the model reads the entry.
    static let suggesting = "Suggesting a mood…"

    /// The Done line: "Add mood: Happy · Fitness?".
    static func addMood(_ checkIn: MoodCheckIn) -> String {
        "Add mood: \(checkIn.extra.text)?"
    }

    /// "Reading 3 of 10…".
    static func reading(done: Int, total: Int) -> String {
        "Reading \(done) of \(total)…"
    }

    /// "4 saved · 2 to check · 1 skipped".
    static func summary(saved: Int, review: Int, skipped: Int) -> String {
        "\(saved) saved · \(review) to check · \(skipped) skipped"
    }

    /// After Stop: "Stopped · 2 saved · 1 to check · 5 not read".
    static func stoppedSummary(saved: Int, review: Int, left: Int) -> String {
        "Stopped · \(saved) saved · \(review) to check · \(left) not read"
    }

    /// A new run with no entry to read.
    static let nothingToRead = "Every entry has a mood."
}
