import Foundation
import OpenJournalCore
import SwiftUI
import Testing
import UIKit
@testable import OpenJournal

/// Search in the app: it runs after a pause in typing, off the main actor, on the entries in memory; a newer query
/// always wins; it follows the entries as they change; the lock drops it with everything it found.
@MainActor
struct SearchModelTests {
    private func entry(_ day: String, title: String? = nil, body: String, places: [Place] = []) -> Entry {
        let written = Date(timeIntervalSince1970: 1_797_516_309)
        return Entry(
            id: UUID(), day: day, timeZone: "America/Sao_Paulo", createdAt: written, updatedAt: written, title: title,
            body: body, places: places)
    }

    /// A loaded repository holding `entries`, and the saved entries.
    private func journal(_ entries: [Entry]) async throws -> (TestJournal, [Entry]) {
        let journal = try TestJournal()
        try await journal.repository.load()
        var saved: [Entry] = []
        for entry in entries { saved.append(try await journal.repository.save(entry, original: nil)) }
        return (journal, saved)
    }

    private func ids(_ results: SearchResults) -> [UUID] {
        results.months.flatMap(\.hits).map(\.id)
    }

    /// The queries that reached the end of their search, in order (`SearchModel.beforeShowing`).
    @MainActor private final class RunLog {
        var queries: [String] = []
    }

    @Test func typingSearchesAfterDebounce() async throws {
        let (journal, saved) = try await journal([entry("2026-12-17", body: "Fomos à praia, coração cheio.")])
        defer { journal.cleanUp() }
        let model = SearchModel(repository: journal.repository, debounce: .milliseconds(300))
        // Typed quickly: each letter restarts the wait.
        for typed in ["p", "pr", "pra", "prai", "praia"] { model.query = typed }
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.runCount == 0)
        #expect(model.results == .empty)
        #expect(await eventually { model.results.months.count == 1 })
        // One search ran, for the whole word.
        #expect(model.runCount == 1)
        #expect(ids(model.results) == [saved[0].id])
        let snippet = model.results.months[0].hits[0].snippet
        #expect(snippet.marks.map { String(snippet.text[$0]) } == ["praia"])

        // An empty field shows no results, at once.
        model.query = " "
        #expect(model.results == .empty)
    }

    /// While the search for the current words waits or runs, its results are not known yet ("No results" waits).
    @Test func searchingUntilTheResultsAreIn() async throws {
        let (journal, _) = try await journal([entry("2026-12-17", body: "praia")])
        defer { journal.cleanUp() }
        let model = SearchModel(repository: journal.repository, debounce: .milliseconds(100))
        #expect(!model.isSearching)
        model.query = "zebra"
        #expect(model.isSearching && model.results == .empty)
        #expect(await eventually { model.runCount == 1 && !model.isSearching })
        #expect(model.results.isEmpty)
        model.query = "praia"
        #expect(model.isSearching)
        #expect(await eventually { !model.isSearching })
        #expect(model.results.hitCount == 1)
        // An empty field and a reset search nothing.
        model.query = "praia "
        model.query = ""
        #expect(!model.isSearching)
        model.query = "praia"
        model.reset()
        #expect(!model.isSearching)
    }

    @Test func newerQueryWins() async throws {
        let (journal, saved) = try await journal([
            entry("2026-12-17", body: "Um dia de praia."), entry("2026-12-16", body: "Um prato de arroz."),
        ])
        defer { journal.cleanUp() }
        let model = SearchModel(repository: journal.repository, debounce: .zero)
        let log = RunLog()
        let gate = TestGate()
        model.beforeShowing = { query in
            log.queries.append(query)
            // The search for "pr" ends only after "praia" has shown.
            if query == "pr" { await gate.wait() }
        }
        model.query = "pr"
        #expect(await eventually { log.queries == ["pr"] })
        model.query = "praia"
        #expect(await eventually { ids(model.results) == [saved[0].id] })
        gate.open()
        // The older search ends later; its results ("praia" and "prato") never show.
        for _ in 0..<50 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(log.queries == ["pr", "praia"])
        #expect(ids(model.results) == [saved[0].id])
    }

    @Test func searchSeesNewEntries() async throws {
        let (journal, _) = try await journal([])
        defer { journal.cleanUp() }
        let model = SearchModel(repository: journal.repository, debounce: .zero)
        model.query = "neve"
        #expect(await eventually { model.runCount == 1 })
        #expect(model.results.isEmpty && model.years.isEmpty)

        // A save shows in the results without a new query; so does each later change.
        let first = try await journal.repository.save(entry("2025-12-18", body: "Primeira neve."), original: nil)
        #expect(await eventually { ids(model.results) == [first.id] })
        #expect(model.years == [2025])
        let second = try await journal.repository.save(entry("2026-01-02", body: "Mais neve."), original: nil)
        #expect(await eventually { ids(model.results) == [second.id, first.id] })
        #expect(model.years == [2026, 2025])
        var edited = first
        edited.body = "Sol."
        _ = try await journal.repository.save(edited, original: first)
        #expect(await eventually { ids(model.results) == [second.id] })
        try await journal.repository.delete(second)
        #expect(await eventually { model.results.isEmpty })
        #expect(model.years == [2025])
    }

    @Test func filterRunsAtOnceAndBrowses() async throws {
        let park = Place(name: "Ibirapuera", latitude: -23.58, longitude: -46.65, source: .search)
        let (journal, saved) = try await journal([
            entry("2026-12-17", body: "Corrida.", places: [park]), entry("2025-06-01", body: "Chuva."),
        ])
        defer { journal.cleanUp() }
        // A long wait for typing: a chip does not wait for it.
        let model = SearchModel(repository: journal.repository, debounce: .seconds(30))
        #expect(model.years == [2026, 2025])
        model.filter = SearchFilter(year: 2025)
        #expect(await eventually { ids(model.results) == [saved[1].id] })
        model.filter = SearchFilter(withPlaces: true)
        #expect(await eventually { ids(model.results) == [saved[0].id] })
        // "All" with no query shows nothing.
        model.filter = SearchFilter()
        #expect(model.results == .empty)
    }

    @Test func resetKeepsNothingShown() async throws {
        let (journal, _) = try await journal([entry("2026-12-17", body: "praia")])
        defer { journal.cleanUp() }
        let model = SearchModel(repository: journal.repository, debounce: .zero)
        model.query = "praia"
        model.filter = SearchFilter(year: 2026)
        #expect(await eventually { !model.results.isEmpty })
        model.reset()
        #expect(model.query.isEmpty && model.filter.isEmpty && model.results == .empty)
        // A search that was still running does not show after the reset.
        model.query = "praia"
        model.reset()
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.results == .empty)
    }

    /// A row shows the text as it is, with the marked words in bold: the marks index that same string.
    @Test func rowTextKeepsTheShownStringAndBoldsTheMarks() async throws {
        let (journal, _) = try await journal([
            entry("2026-12-17", title: "Dia de praia", body: "Fomos à praia, coração.")
        ])
        defer { journal.cleanUp() }
        let model = SearchModel(repository: journal.repository, debounce: .zero)
        model.query = "PRAIA coracao"
        #expect(await eventually { model.results.hitCount == 1 })
        let hit = model.results.months[0].hits[0]
        let snippet = SearchResultsView.attributed(hit.snippet)
        #expect(String(snippet.characters) == "Fomos à praia, coração.")
        let bold = snippet.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }
            .map { String(snippet[$0.range].characters) }
        #expect(bold == ["praia", "coração"])
        let title = try #require(hit.title.map(SearchResultsView.attributed))
        #expect(String(title.characters) == "Dia de praia")
    }

    /// The marks use the accent. In dark mode the accent is the lighter #8276EE, which reads on the dark rows.
    @Test func marksUseTheAccent() throws {
        #expect(SearchResultsView.markColor == Color.accentColor)
        let accent = try #require(UIColor(named: "AccentColor"))
        func rgb(_ style: UIUserInterfaceStyle) -> [Int] {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            accent.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
                .getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return [red, green, blue].map { Int(($0 * 255).rounded()) }
        }
        #expect(rgb(.light) == [0x5B, 0x4B, 0xDB])
        #expect(rgb(.dark) == [0x82, 0x76, 0xEE])
    }

    // MARK: Lock

    @Test func lockClearsSearch() async throws {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        try vault.store("token", for: .deviceToken)
        try vault.store("immich", for: .immichAPIKey)
        let suite = "SearchModelTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var config = AppConfig(defaults: defaults)
        config.serverURL = URL(string: "https://journal.example.test")
        config.immichURL = URL(string: "https://immich.example.test")
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        let api = InMemoryJournalAPI()
        let model = AppModel(
            vault: vault, config: config, storeDirectory: folder.url, makeAPI: { _, _ in api },
            makeKeyringServer: { _, _ in api }, notificationCenter: NotificationCenter(),
            notifications: FakeNotifications(), marker: marker, moodInferrer: nil)
        #expect(model.search == nil)

        await model.unlock()
        let search = try #require(model.search)
        let repository = try #require(model.repository)
        _ = try await repository.save(entry("2026-12-17", body: "Um segredo na praia."), original: nil)
        search.query = "praia"
        #expect(await eventually { search.results.hitCount == 1 })
        #expect(search.years == [2026])

        model.lockNow()
        #expect(model.search == nil)
        // The model a view may still hold has dropped the query, the results and the years.
        #expect(search.query.isEmpty && search.results == .empty && search.years.isEmpty)
        // It stays empty: a late query (after the typing pause) runs no search at all.
        search.query = "praia"
        try await Task.sleep(for: .milliseconds(500))
        #expect(search.results == .empty && search.runCount == 1)

        // The next unlock makes a new, empty search.
        await model.unlock()
        let next = try #require(model.search)
        #expect(next !== search && next.query.isEmpty && next.results == .empty)
    }
}
