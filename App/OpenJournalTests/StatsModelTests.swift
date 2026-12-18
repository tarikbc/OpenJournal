import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The Stats page's model: it counts a snapshot of the entries off the main thread, a newer count always wins, and the
/// lock leaves it holding nothing. Its words follow the iPhone's language.
@MainActor
struct StatsModelTests {
    /// Friday 18 December 2026, 21:00 on this iPhone's clock: journal day 2026-12-18.
    private static var now: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 21)) ?? Date()
    }

    private func d(_ text: String) -> CalendarDay {
        CalendarDay(text)!
    }

    private func entry(_ day: String, title: String? = nil, body: String = "Notes") -> Entry {
        let written = Date(timeIntervalSince1970: 1_797_516_309)
        return Entry(
            id: UUID(), day: day, timeZone: "America/Sao_Paulo", createdAt: written, updatedAt: written, title: title,
            body: body)
    }

    /// A loaded repository holding `entries`, and the saved entries.
    private func journal(_ entries: [Entry]) async throws -> (TestJournal, [Entry]) {
        let journal = try TestJournal()
        try await journal.repository.load()
        var saved: [Entry] = []
        for entry in entries { saved.append(try await journal.repository.save(entry, original: nil)) }
        return (journal, saved)
    }

    private func threeDays() -> [Entry] {
        [entry("2026-12-15"), entry("2026-12-16"), entry("2026-12-17")]
    }

    /// The counted entries of the stats shown; nil when none are shown.
    private func entryCount(_ model: StatsModel) -> Int? {
        if case .ready(let stats) = model.state { return stats.content.entryCount }
        return nil
    }

    /// Counts the computations; a call whose number is in `blocked` waits for its semaphore first.
    private final class Computations: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private let blocked: [Int: DispatchSemaphore]

        init(blocked: [Int: DispatchSemaphore] = [:]) {
            self.blocked = blocked
        }

        var count: Int { lock.withLock { calls } }

        func compute(_ entries: [Entry], _ today: CalendarDay, _ start: CalendarDay?) -> JournalStats {
            let call = lock.withLock {
                calls += 1
                return calls
            }
            blocked[call]?.wait()
            return JournalStats(entries: entries, today: today, habitStart: start)
        }
    }

    @Test func refreshComputesStats() async throws {
        let (journal, _) = try await journal(threeDays())
        defer { journal.cleanUp() }
        let model = StatsModel(repository: journal.repository, habitStart: { "2026-12-01" }, now: { Self.now })
        #expect(model.state == .idle)

        await model.refresh()
        guard case .ready(let stats) = model.state else {
            Issue.record("expected stats, got \(model.state)")
            return
        }
        #expect(stats.content.entryCount == 3)
        #expect(stats.consistency.start == d("2026-12-01"))
        // Today is the journal day of the app clock.
        #expect(stats.today == d("2026-12-18"))
        #expect(stats.habit.currentStreak == 3)
    }

    @Test func statsComputeOffTheMainThread() async throws {
        let (journal, _) = try await journal(threeDays())
        defer { journal.cleanUp() }
        let onMain = Flag(true)
        let model = StatsModel(
            repository: journal.repository, habitStart: { nil }, now: { Self.now },
            compute: { entries, today, start in
                onMain.value = Thread.isMainThread
                return JournalStats(entries: entries, today: today, habitStart: start)
            })
        await model.refresh()
        #expect(entryCount(model) == 3)
        #expect(onMain.value == false)
    }

    @Test func newerRefreshWins() async throws {
        let (journal, _) = try await journal(threeDays())
        defer { journal.cleanUp() }
        let first = DispatchSemaphore(value: 0)
        let third = DispatchSemaphore(value: 0)
        let computations = Computations(blocked: [1: first, 3: third])
        let model = StatsModel(
            repository: journal.repository, habitStart: { nil }, now: { Self.now },
            compute: { computations.compute($0, $1, $2) })

        // The first count waits; with nothing shown yet, the page says it is counting.
        let older = Task { await model.refresh() }
        #expect(await eventually { computations.count == 1 })
        #expect(model.state == .counting)

        // A newer count, with one more entry, ends first.
        _ = try await journal.repository.save(entry("2026-12-18"), original: nil)
        await model.refresh()
        #expect(entryCount(model) == 4)

        // The older count ends later: its 3 entries never show.
        first.signal()
        await older.value
        #expect(entryCount(model) == 4)

        // A count while stats show keeps them on screen until it ends.
        let later = Task { await model.refresh() }
        #expect(await eventually { computations.count == 3 })
        #expect(entryCount(model) == 4)
        third.signal()
        await later.value
        #expect(entryCount(model) == 4)
    }

    /// The lock rule: after `clear()` the model holds no stats, reads no entry, and never counts again, also when a
    /// count was running.
    @Test func clearDropsEverything() async throws {
        let (journal, saved) = try await journal([entry("2026-12-16", title: "Snow"), entry("2026-12-17")])
        defer { journal.cleanUp() }
        let gate = DispatchSemaphore(value: 0)
        let computations = Computations(blocked: [2: gate])
        let model = StatsModel(
            repository: journal.repository, habitStart: { nil }, now: { Self.now },
            compute: { computations.compute($0, $1, $2) })
        await model.refresh()
        #expect(entryCount(model) == 2)
        // A row reads its entry's title from the open journal.
        #expect(model.entry(saved[0].id)?.title == "Snow")
        #expect(model.entry(UUID()) == nil)

        // A count runs when the journal locks: its stats never show.
        let running = Task { await model.refresh() }
        #expect(await eventually { computations.count == 2 })
        model.clear()
        #expect(model.state == .idle)
        #expect(model.entry(saved[0].id) == nil)
        gate.signal()
        await running.value
        #expect(model.state == .idle)

        // A page that still holds the model counts nothing.
        await model.refresh()
        #expect(model.state == .idle)
        #expect(computations.count == 2)
        #expect(model.entry(saved[0].id) == nil)
    }

    @Test func copy() {
        let us = Locale(identifier: "en_US")
        let gb = Locale(identifier: "en_GB")
        #expect(StatsCopy.writingTimeMissing == "Writing times show after 7 entries written in OpenJournal.")
        #expect(StatsCopy.percent(0.857, locale: us) == "86%")
        #expect(StatsCopy.usualHour(22, locale: gb) == "You usually write around 22:00.")
        #expect(StatsCopy.yearsAgo(1) == "1 year ago")
        #expect(StatsCopy.yearsAgo(7) == "7 years ago")
        #expect(StatsCopy.words(1) == "1 word")
        #expect(StatsCopy.words(1234, locale: us) == "1,234 words")
        #expect(StatsCopy.weekdayName(1, locale: us) == "Sunday")
        #expect(StatsCopy.dayShare(journaled: 13, days: 15) == "13 of 15 days")
        #expect(
            StatsCopy.countedFrom(d("2024-09-01"), locale: us)
                == "Counted from your habit start, Sep 1, 2024. Today counts once it has an entry.")
    }
}
