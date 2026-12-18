import Foundation
import Testing

@testable import OpenJournalCore

/// The consistency numbers of the Stats page: journaled days per month, year and weekday from the habit start, and the
/// heat map. Every count uses journal days (`Entry.day`), never the time an entry was written.
struct ConsistencyStatsTests {
    private func month(_ year: Int, _ month: Int) -> StatsMonth {
        StatsMonth(year: year, month: month)
    }

    /// The cell of `day` in `map`, nil when the grid has none.
    private func cell(_ day: CalendarDay, in map: HeatMap) -> HeatCell? {
        map.weeks.joined().compactMap { $0 }.first { $0.day == day }
    }

    // MARK: HabitStats from entries

    @Test func habitFromEntriesSplitsCopies() {
        let today = d("2026-12-15")
        let original = entry("2026-12-11")
        let entries = [original, entry("2026-12-11"), entry("2026-12-12", conflictOf: original.id)]
        #expect(
            HabitStats(entries: entries, today: today)
                == HabitStats(entryDays: ["2026-12-11", "2026-12-11"], today: today, conflictCopyDays: ["2026-12-12"]))
        #expect(
            HabitStats(entries: entries, today: today, start: d("2026-12-01"))
                == HabitStats(
                    entryDays: ["2026-12-11", "2026-12-11"], today: today, start: d("2026-12-01"),
                    conflictCopyDays: ["2026-12-12"]))
        // A copy fills its day but is not a second entry of it: the day next to an empty day is not crowded.
        let kept = entry("2026-12-13")
        let pair = HabitStats(entries: [kept, entry("2026-12-13", conflictOf: kept.id)], today: today)
        #expect(pair.counts[d("2026-12-13")] == 2 && pair.daysToFill == [d("2026-12-14")])
        #expect(pair.crowdedDays.isEmpty)
        // In consistency the copy's day counts as journaled, and only that day.
        let c = JournalStats(entries: entries, today: today).consistency
        #expect(c.journaledDays == 2 && c.firstDay == d("2026-12-11"))
        #expect(c.months == [MonthShare(month: month(2026, 12), journaled: 2, days: 4)])
    }

    // MARK: Months and years

    private var habitDays: [String] { ["2025-12-01", "2025-12-30", "2026-01-01", "2026-01-02"] }

    @Test func monthsAndYearsFromHabitStart() {
        let stats = JournalStats(
            entries: habitDays.map { entry($0) }, today: d("2026-01-03"), habitStart: d("2025-12-30"))
        let c = stats.consistency
        #expect(c.journaledDays == 4 && c.firstDay == d("2025-12-01"))
        #expect(c.start == d("2025-12-30") && c.lastCounted == d("2026-01-02"))
        #expect(
            c.months == [
                MonthShare(month: month(2025, 12), journaled: 1, days: 2),
                MonthShare(month: month(2026, 1), journaled: 2, days: 2),
            ])
        #expect(
            c.years == [YearShare(year: 2025, journaled: 1, days: 2), YearShare(year: 2026, journaled: 2, days: 2)])
        #expect(c.entryYears == [2026, 2025])
        #expect(c.months.map(\.share) == [0.5, 1.0] && c.years.map(\.share) == [0.5, 1.0])
        // A leap February in the middle counts in full; a month before the start does not show.
        let leap = JournalStats(
            entries: daily("2024-01-01", "2024-03-01", except: ["2024-02-10"]).map { entry($0) },
            today: d("2024-03-02"), habitStart: d("2024-01-30"))
        #expect(
            leap.consistency.months == [
                MonthShare(month: month(2024, 1), journaled: 2, days: 2),
                MonthShare(month: month(2024, 2), journaled: 28, days: 29),
                MonthShare(month: month(2024, 3), journaled: 1, days: 1),
            ])
        #expect(leap.consistency.years == [YearShare(year: 2024, journaled: 31, days: 32)])
        #expect(leap.consistency.journaledDays == 60 && leap.consistency.firstDay == d("2024-01-01"))
        // Months carry into the years next to them.
        #expect(
            StatsMonth(year: 2026, month: 13) == month(2027, 1) && StatsMonth(year: 2026, month: 0) == month(2025, 12))
        #expect(StatsMonth(year: 2026, month: -12) == month(2024, 12) && StatsMonth(year: 0, month: 5) == month(1, 1))
        #expect(month(2025, 12) < month(2026, 1) && month(2024, 2).firstDay == d("2024-02-01"))
    }

    @Test func todayCountsOnceItHasAnEntry() {
        let stats = JournalStats(
            entries: (habitDays + ["2026-01-03"]).map { entry($0) }, today: d("2026-01-03"),
            habitStart: d("2025-12-30"))
        let c = stats.consistency
        #expect(c.lastCounted == d("2026-01-03") && c.journaledDays == 5)
        #expect(c.months.last == MonthShare(month: month(2026, 1), journaled: 3, days: 3))
        #expect(c.years.last == YearShare(year: 2026, journaled: 3, days: 3))
        // A start on an empty today, or after today, counts nothing yet.
        for start in ["2026-01-03", "2026-01-09"] {
            let empty = JournalStats(entries: habitDays.map { entry($0) }, today: d("2026-01-03"), habitStart: d(start))
                .consistency
            #expect(empty.start == d(start) && empty.lastCounted == nil && empty.months.isEmpty && empty.years.isEmpty)
            #expect(empty.weekdays.allSatisfy { $0.days == 0 } && empty.journaledDays == 4)
        }
        let first = JournalStats(
            entries: [entry("2026-01-03")], today: d("2026-01-03"), habitStart: d("2026-01-03")
        ).consistency
        #expect(first.lastCounted == d("2026-01-03"))
        #expect(first.months == [MonthShare(month: month(2026, 1), journaled: 1, days: 1)])
    }

    // MARK: Weekdays

    @Test func weekdaysWithStrongestAndWeakest() {
        let days = daily("2026-11-29", "2026-12-14", except: ["2026-12-04", "2026-12-10"])
        let c = JournalStats(entries: days.map { entry($0) }, today: d("2026-12-15"), habitStart: d("2026-11-29"))
            .consistency
        #expect(c.weekdays.map(\.weekday) == [1, 2, 3, 4, 5, 6, 7])
        #expect(c.weekdays.map(\.days) == [3, 3, 2, 2, 2, 2, 2])
        #expect(c.weekdays.map(\.journaled) == [3, 3, 2, 2, 1, 1, 2])
        #expect(c.weekdays[4] == WeekdayShare(weekday: 5, journaled: 1, days: 2))
        #expect(c.strongestWeekday == 1 && c.weakestWeekday == 5)
        // Every counted weekday with the same share: neither a strongest nor a weakest day.
        let even = JournalStats(
            entries: daily("2026-11-29", "2026-12-12").map { entry($0) }, today: d("2026-12-13"),
            habitStart: d("2026-11-29")
        ).consistency
        #expect(even.weekdays.map(\.share) == [1, 1, 1, 1, 1, 1, 1])
        #expect(even.strongestWeekday == nil && even.weakestWeekday == nil)
    }

    @Test func afterMidnightEntryCountsForItsJournalDay() {
        let today = d("2026-12-15")
        let written = entry("2026-12-14", created: "2026-12-15 00:40")
        // Written on the clock day after its journal day (03:40 UTC).
        #expect(written.createdAt == moment("2026-12-15 03:40", zone: "UTC") && written.timeZone == "America/Sao_Paulo")
        let stats = JournalStats(entries: [written], today: today)
        let c = stats.consistency
        #expect(c.journaledDays == 1 && c.firstDay == d("2026-12-14") && stats.habit.currentStreak == 1)
        #expect(c.weekdays[1] == WeekdayShare(weekday: 2, journaled: 1, days: 1) && c.weekdays[2].journaled == 0)
        #expect(c.months == [MonthShare(month: month(2026, 12), journaled: 1, days: 1)])
        let map = stats.heatMap(year: nil, firstWeekday: 1)
        #expect(cell(d("2026-12-14"), in: map) == HeatCell(day: d("2026-12-14"), count: 1))
        #expect(cell(today, in: map) == HeatCell(day: today, count: 0))
        #expect(c.strongestWeekday == nil && c.weakestWeekday == nil)
    }

    // MARK: Heat map

    private var heatEntries: [Entry] {
        ["2025-12-10", "2026-12-14", "2026-12-15", "2026-12-15"].map { entry($0) }
    }

    @Test func heatMapLastTwelveMonths() {
        let today = d("2026-12-15")
        let map = JournalStats(entries: heatEntries, today: today).heatMap(year: nil, firstWeekday: 2)
        #expect(map.first == d("2025-12-16") && map.last == today)
        #expect(map.weeks.count == 53 && map.weeks.allSatisfy { $0.count == 7 })
        #expect(map.weeks[0][0] == nil && map.weeks[0][1]?.day == d("2025-12-16"))
        #expect(map.weeks.last?[1] == HeatCell(day: today, count: 2) && map.weeks.last?[2] == nil)
        #expect(map.filledDays == 2 && map.dayCount == 365)
        #expect(cell(d("2026-12-14"), in: map)?.count == 1 && cell(d("2025-12-10"), in: map) == nil)
        // A first weekday out of 1…7 means Sunday.
        #expect(
            JournalStats(entries: heatEntries, today: today).heatMap(year: nil, firstWeekday: 9)
                == JournalStats(entries: heatEntries, today: today).heatMap(year: nil, firstWeekday: 1))
    }

    @Test func heatMapOfAYear() {
        let stats = JournalStats(entries: heatEntries, today: d("2026-12-15"))
        let map = stats.heatMap(year: 2025, firstWeekday: 1)
        #expect(map.first == d("2025-01-01") && map.last == d("2025-12-31"))
        #expect(map.weeks.count == 53 && map.weeks.allSatisfy { $0.count == 7 })
        #expect(map.weeks[0][2] == nil && map.weeks[0][3]?.day == d("2025-01-01"))
        #expect(map.weeks.last?[3]?.day == d("2025-12-31") && map.weeks.last?[4] == nil)
        #expect(map.filledDays == 1 && map.dayCount == 365)
        #expect(cell(d("2025-12-10"), in: map)?.count == 1)
        // A year after today has no weeks.
        let later = stats.heatMap(year: 2027, firstWeekday: 1)
        #expect(later.weeks.isEmpty && later.filledDays == 0 && later.dayCount == 0)
        #expect(stats.heatMap(year: 0, firstWeekday: 1).weeks.isEmpty)
        // Also when today is in the first week of that year (31 December 2026 is a Thursday).
        let newYearsEve = JournalStats(entries: heatEntries, today: d("2026-12-31"))
        #expect(newYearsEve.heatMap(year: 2027, firstWeekday: 1).weeks.isEmpty)
        // This year runs to today.
        let now = stats.heatMap(year: 2026, firstWeekday: 1)
        #expect(now.last == d("2026-12-15") && now.dayCount == 349 && now.filledDays == 2)
    }

    @Test func futureAndMalformedDaysDoNotCount() {
        let today = d("2026-12-15")
        let base = JournalStats(entries: heatEntries, today: today)
        let stats = JournalStats(entries: heatEntries + [entry("2026-12-20"), entry("x")], today: today)
        #expect(stats.consistency == base.consistency)
        #expect(stats.consistency.journaledDays == 3 && stats.consistency.entryYears == [2026, 2025])
        let year = stats.heatMap(year: 2026, firstWeekday: 1)
        #expect(year.first == d("2026-01-01") && year.last == today)
        #expect(year.weeks.joined().allSatisfy { ($0?.day ?? today) <= today })
        #expect(cell(d("2026-12-20"), in: year) == nil && year.weeks.last?[3] == nil)
        #expect(year == base.heatMap(year: 2026, firstWeekday: 1) && year.filledDays == 2)
    }

    @Test func noEntries() {
        let stats = JournalStats(entries: [], today: d("2026-12-15"))
        let c = stats.consistency
        #expect(c.journaledDays == 0 && c.firstDay == nil && c.start == nil && c.lastCounted == nil)
        #expect(c.months.isEmpty && c.years.isEmpty && c.entryYears.isEmpty)
        #expect(c.weekdays.map(\.weekday) == [1, 2, 3, 4, 5, 6, 7])
        #expect(c.weekdays.allSatisfy { $0.days == 0 && $0.journaled == 0 && $0.share == 0 })
        #expect(c.strongestWeekday == nil && c.weakestWeekday == nil)
        let map = stats.heatMap(year: nil, firstWeekday: 1)
        #expect(map.filledDays == 0 && map.dayCount == 365)
    }
}
