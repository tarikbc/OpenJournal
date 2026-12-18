import Foundation
import Observation
import OpenJournalCore

/// On-device search over the open journal (screen 7): the query, the filter chips, and the results.
///
/// A search runs after a pause in typing (`debounce`; a chip runs at once), off the main actor, on a snapshot of the
/// repository's decrypted entries. A newer query or filter cancels the older run, and an older run never shows its
/// results after a newer one. When the entries change (a save, a delete, a sync), the search runs again by itself.
///
/// The search index (`SearchIndex`: the entries' text, folded) is made on the first search and kept in memory only,
/// for the next searches; after a change of the entries, the next search makes it again from the entries that
/// changed. Nothing here writes to disk, logs, or goes to Spotlight or the pasteboard. The app makes this model at
/// unlock; the lock calls `clear()` and drops it.
@MainActor @Observable
final class SearchModel {
    /// What the search field holds. A change runs the search after `debounce`.
    var query: String {
        get { storedQuery }
        set {
            guard newValue != storedQuery else { return }
            storedQuery = newValue
            run(after: debounce)
        }
    }

    /// The chips. A change runs the search at once.
    var filter: SearchFilter {
        get { storedFilter }
        set {
            guard newValue != storedFilter else { return }
            storedFilter = newValue
            run(after: nil)
        }
    }

    /// The results of the latest query and filter; `.empty` for an empty query with no filter.
    private(set) var results: SearchResults = .empty
    /// The years with entries, newest first (one chip each).
    private(set) var years: [Int] = []
    /// A search for the current query and filter waits or runs: `results` are not for them yet.
    private(set) var isSearching = false

    /// The searches that started after their wait, for tests.
    @ObservationIgnored private(set) var runCount = 0
    /// Runs after a search and before its results show (tests hold an older run here).
    @ObservationIgnored var beforeShowing: (@MainActor (String) async -> Void)?

    private var storedQuery = ""
    private var storedFilter = SearchFilter()
    @ObservationIgnored private let repository: JournalRepository
    @ObservationIgnored private let debounce: Duration
    /// The running or waiting search: the only one that may show its results. A new one cancels it.
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The last index made; the next one keeps its entries that did not change.
    @ObservationIgnored private var index: SearchIndex?
    /// The index of the entries as they are now (made or being made); nil after a change of the entries.
    @ObservationIgnored private var currentIndexTask: Task<SearchIndex, Never>?
    /// Set by `clear()`: the model is empty for good.
    @ObservationIgnored private var isCleared = false

    init(repository: JournalRepository, debounce: Duration = .milliseconds(200)) {
        self.repository = repository
        self.debounce = debounce
        years = EntrySearch.years(in: repository.entries)
        observeEntries()
    }

    /// True when the query has a word or a chip is on.
    var isActive: Bool {
        !storedQuery.allSatisfy(\.isWhitespace) || !storedFilter.isEmpty
    }

    /// Makes the index ahead of the first query (the search field opened).
    func prepare() {
        _ = indexTask()
    }

    /// The search closed: no query, no chip, no results. The index stays for the next search while unlocked.
    func reset() {
        task?.cancel()
        task = nil
        storedQuery = ""
        storedFilter = SearchFilter()
        results = .empty
        isSearching = false
    }

    /// The journal locked: drops the query, the results, the years and the index, and never searches again.
    func clear() {
        reset()
        isCleared = true
        currentIndexTask?.cancel()
        currentIndexTask = nil
        index = nil
        years = []
        beforeShowing = nil
    }

    // MARK: Running

    /// Starts a search for the query and filter as they are now, after `delay`. The search before it is cancelled, and
    /// its results never show.
    private func run(after delay: Duration?) {
        task?.cancel()
        task = nil
        guard isActive else {
            results = .empty
            isSearching = false
            return
        }
        isSearching = true
        let query = storedQuery
        let filter = storedFilter
        task = Task { [weak self] in
            if let delay, delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, let indexTask = self.indexTask() else { return }
            let index = await indexTask.value
            guard !Task.isCancelled else { return }
            self.runCount += 1
            let found = await Task.detached(priority: .userInitiated) {
                EntrySearch.search(query, in: index, filter: filter)
            }.value
            await self.beforeShowing?(query)
            // A newer query, a chip, `reset()` or `clear()` cancelled this search: its results never show.
            guard !Task.isCancelled else { return }
            self.results = found
            self.isSearching = false
        }
    }

    /// The index of the entries as they are now: made off the main actor from a snapshot of the entries, keeping what
    /// did not change since the last index. Nil after `clear()`, so a cleared model never searches again.
    private func indexTask() -> Task<SearchIndex, Never>? {
        guard !isCleared else { return nil }
        if let currentIndexTask { return currentIndexTask }
        let entries = repository.entries
        let previous = index
        let made = Task.detached(priority: .userInitiated) { SearchIndex(entries, reusing: previous) }
        currentIndexTask = made
        Task { [weak self] in
            let index = await made.value
            guard let self, self.currentIndexTask == made else { return }
            self.index = index
        }
        return made
    }

    // MARK: Entries

    /// Runs `entriesChanged()` after each change of `repository.entries`.
    private func observeEntries() {
        withObservationTracking {
            _ = repository.entries
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isCleared else { return }
                self.entriesChanged()
                self.observeEntries()
            }
        }
    }

    /// The entries changed: the next search makes a new index, the years follow, and an open search runs again.
    private func entriesChanged() {
        currentIndexTask = nil
        years = EntrySearch.years(in: repository.entries)
        if isActive { run(after: nil) }
    }
}
