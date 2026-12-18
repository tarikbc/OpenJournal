import Foundation
import Testing

@testable import OpenJournalCore

/// Journal days, month grids, streaks, the habit start and the days to fill. Every count uses journal days
/// (`Entry.day` strings), never clock times.
struct HabitStatsTests {
    private func d(_ text: String) -> CalendarDay {
        guard let day = CalendarDay(text) else { preconditionFailure("not a day: \(text)") }
        return day
    }

    /// The day strings from `first` through `last`, without the days in `except`.
    private func daily(_ first: String, _ last: String, except: Set<String> = []) -> [String] {
        var days: [String] = []
        var day = d(first)
        while day <= d(last) {
            if !except.contains(day.text) { days.append(day.text) }
            day = day.adding(days: 1)
        }
        return days
    }

    /// Dec 1–10 except Dec 4, Dec 12 twice, Dec 14 (today is Dec 15).
    private var fixture: [String] {
        daily("2026-12-01", "2026-12-10", except: ["2026-12-04"]) + ["2026-12-12", "2026-12-12", "2026-12-14"]
    }

    // MARK: CalendarDay and MonthGrid

    @Test func dayArithmetic() {
        #expect(d("2024-02-28").adding(days: 1).text == "2024-02-29")
        #expect(d("2026-12-31").adding(days: 1).text == "2027-01-01")
        #expect(d("2026-03-08").adding(days: 1).text == "2026-03-09")
        #expect(d("2024-01-01").days(to: d("2025-01-01")) == 366)
        #expect(CalendarDay("2026-02-31") == nil && CalendarDay("2026-2-3") == nil && CalendarDay("") == nil)
        #expect(d("2026-12-18").weekday == 6)
        // More arithmetic: back over a year end and a leap day, a whole non-leap year, weekdays at both ends.
        #expect(d("2025-01-01").adding(days: -1).text == "2024-12-31")
        #expect(d("2024-03-01").adding(days: -1).text == "2024-02-29")
        #expect(d("2025-03-01").adding(days: -1).text == "2025-02-28")
        #expect(d("2025-01-01").days(to: d("2026-01-01")) == 365)
        #expect(d("2026-12-18").days(to: d("2026-12-15")) == -3)
        #expect(d("2026-12-20").weekday == 1 && d("2026-12-19").weekday == 7 && d("1970-01-01").weekday == 5)
        #expect(d("2000-02-29").adding(days: 365).text == "2001-02-28")
        // Only yyyy-MM-dd with real dates.
        for bad in ["2026-13-01", "2026-00-10", "2026-12-00", "2025-02-29", "2026-12-1", "2026/12/18", "x",
            "2026-12-18 ", "+026-12-18", "２０２６-12-18"]
        {
            #expect(CalendarDay(bad) == nil, "\(bad)")
        }
        #expect(CalendarDay("2024-02-29")?.text == "2024-02-29")
        #expect(d("2026-01-05").description == "2026-01-05")
        #expect(d("2026-12-17") < d("2026-12-18") && d("2025-12-31") < d("2026-01-01"))
    }

    @Test func monthGridStartsOnFirstWeekday() {
        let dec = MonthGrid.months(from: d("2026-12-05"), through: d("2026-12-18"), firstWeekday: 2)
        #expect(
            dec.count == 1 && dec[0].cells.count == 32 && dec[0].cells[0] == nil && dec[0].cells[1] == d("2026-12-01"))
        #expect(
            MonthGrid.months(from: d("2026-11-30"), through: d("2027-01-01"), firstWeekday: 1).map(\.month)
                == [11, 12, 1])
        // Sunday first: 1 December 2026 is a Tuesday, two empty cells before it; the month ends with its last day.
        let sunday = MonthGrid.months(from: d("2026-12-01"), through: d("2026-12-01"), firstWeekday: 1)[0]
        #expect(sunday.cells.prefix(3) == [nil, nil, d("2026-12-01")])
        #expect(sunday.cells.last == d("2026-12-31") && sunday.year == 2026 && sunday.id == "2026-12")
        // A month that starts on the first weekday has no empty cell; February 2024 has 29 days.
        let feb = MonthGrid.months(from: d("2024-02-10"), through: d("2024-02-10"), firstWeekday: 5)[0]
        #expect(feb.cells.first == d("2024-02-01") && feb.cells.count == 29)
        #expect(MonthGrid.months(from: d("2026-12-18"), through: d("2026-12-01"), firstWeekday: 1).isEmpty)
    }

    // MARK: Streaks and days to fill

    @Test func streaksAndDaysToFill() {
        let s = HabitStats(entryDays: fixture, today: d("2026-12-15"))
        #expect(s.start == d("2026-12-01") && s.currentStreak == 1 && s.longestStreak == 6)
        #expect(s.daysToFill.map(\.text) == ["2026-12-13", "2026-12-11", "2026-12-04"])
        #expect(s.crowdedDays == [d("2026-12-12")])
        #expect(s.state(of: d("2026-12-12")) == .filled(count: 2) && s.state(of: d("2026-12-15")) == .open)
        #expect(s.state(of: d("2026-11-30")) == .beforeStart && s.state(of: d("2026-12-16")) == .future)
        #expect(s.emptyNeighbours(of: d("2026-12-12")).map(\.text) == ["2026-12-11", "2026-12-13"])
        #expect(s.state(of: d("2026-12-13")) == .toFill && s.state(of: d("2026-12-14")) == .filled(count: 1))
        #expect(s.counts[d("2026-12-12")] == 2 && s.counts[d("2026-12-04")] == nil && s.automaticStart == s.start)
        #expect(s.emptyNeighbours(of: d("2026-12-02")).isEmpty)
        #expect(s.emptyNeighbours(of: d("2026-12-14")).map(\.text) == ["2026-12-13", "2026-12-15"])
    }

    @Test func todaysEntryExtendsStreak() {
        let without = HabitStats(entryDays: fixture, today: d("2026-12-15"))
        let s = HabitStats(entryDays: fixture + ["2026-12-15"], today: d("2026-12-15"))
        #expect(s.currentStreak == 2)
        #expect(s.daysToFill == without.daysToFill)
        #expect(s.state(of: d("2026-12-15")) == .filled(count: 1))
        // Today empty and yesterday empty: no current streak (today itself does not break it, yesterday does).
        let broken = HabitStats(entryDays: fixture, today: d("2026-12-16"))
        #expect(broken.currentStreak == 0 && broken.daysToFill.first == d("2026-12-15"))
    }

    @Test func crowdedDayNextToToday() {
        // Two entries yesterday and none today: today is still open, so yesterday is crowded and today is offered.
        let s = HabitStats(entryDays: ["2026-12-13", "2026-12-14", "2026-12-14"], today: d("2026-12-15"))
        #expect(s.crowdedDays == [d("2026-12-14")])
        #expect(s.emptyNeighbours(of: d("2026-12-14")) == [d("2026-12-15")])
        // A day with two entries and no empty day next to it is not crowded.
        let full = HabitStats(
            entryDays: ["2026-12-13", "2026-12-14", "2026-12-14", "2026-12-15"], today: d("2026-12-15"))
        #expect(full.crowdedDays.isEmpty && full.state(of: d("2026-12-14")) == .filled(count: 2))
    }

    @Test func conflictCopiesFillTheirDayButNeverCrowdIt() {
        // An entry and its conflict copy on the 12th, the 11th and 13th empty: filled with 2, not crowded.
        let s = HabitStats(
            entryDays: ["2026-12-10", "2026-12-12", "2026-12-14"], today: d("2026-12-15"),
            conflictCopyDays: ["2026-12-12"])
        #expect(s.counts[d("2026-12-12")] == 2 && s.state(of: d("2026-12-12")) == .filled(count: 2))
        #expect(s.crowdedDays.isEmpty)
        // A day with only a copy (its original deleted) still has an entry: not a day to fill, and in the streaks.
        let copyOnly = HabitStats(
            entryDays: ["2026-12-12", "2026-12-14"], today: d("2026-12-15"), conflictCopyDays: ["2026-12-13"])
        #expect(copyOnly.daysToFill.isEmpty && copyOnly.currentStreak == 3)
        // Two entries and a copy: crowded.
        let crowded = HabitStats(
            entryDays: ["2026-12-10", "2026-12-12", "2026-12-12", "2026-12-14"], today: d("2026-12-15"),
            conflictCopyDays: ["2026-12-12"])
        #expect(crowded.crowdedDays == [d("2026-12-12")] && crowded.counts[d("2026-12-12")] == 3)
    }

    // MARK: Habit start

    @Test func automaticStartSkipsOldEntriesBeforeALongBreak() {
        // Every 5th day from 1 September is empty: 5, 10, 15 September and so on (1 September has an entry).
        var habit: [String] = []
        for (index, day) in daily("2024-09-01", "2024-12-31").enumerated() where index % 5 != 4 {
            habit.append(day)
        }
        #expect(habit.first == "2024-09-01" && !habit.contains("2024-09-05") && habit.contains("2024-09-06"))
        let s = HabitStats(entryDays: daily("2023-12-22", "2023-12-31") + habit, today: d("2025-01-01"))
        #expect(s.automaticStart == d("2024-09-01") && s.start == d("2024-09-01"))
        #expect(s.daysToFill.last == d("2024-09-05") && !s.daysToFill.contains(d("2024-01-01")))
        #expect(s.state(of: d("2023-12-25")) == .filled(count: 1) && s.state(of: d("2024-01-01")) == .beforeStart)
    }

    @Test func longestStretchWinsAfterABreakOver14Days() {
        let days = daily("2025-01-01", "2025-01-31") + daily("2025-02-21", "2025-03-31")
        let s = HabitStats(entryDays: days, today: d("2025-04-01"))
        #expect(s.automaticStart == d("2025-02-21"))
        #expect(s.longestStreak == 39 && s.currentStreak == 39)
    }

    @Test func breakOf14DaysDoesNotSplit() {
        let days = daily("2025-01-01", "2025-01-10") + daily("2025-01-25", "2025-01-30")
        let s = HabitStats(entryDays: days, today: d("2025-01-31"))
        #expect(s.automaticStart == d("2025-01-01"))
        #expect(s.daysToFill.count == 14)
        // Exactly 14 empty days before a longer stretch: still one stretch, so it starts at the first day.
        let joined = HabitStats(
            entryDays: daily("2025-01-01", "2025-01-05") + daily("2025-01-20", "2025-01-30"), today: d("2025-01-31"))
        #expect(joined.automaticStart == d("2025-01-01"))
        // One day more (15 empty days) splits it: the longer stretch is the first one.
        let split = HabitStats(
            entryDays: daily("2025-01-01", "2025-01-10") + daily("2025-01-26", "2025-01-30"), today: d("2025-01-31"))
        #expect(split.automaticStart == d("2025-01-01"))
        let later = HabitStats(
            entryDays: daily("2025-01-01", "2025-01-04") + daily("2025-01-20", "2025-01-30"), today: d("2025-01-31"))
        #expect(later.automaticStart == d("2025-01-20"))
    }

    @Test func equalStretchesPickTheLaterOne() {
        // 10 January and 9 February are 30 days apart.
        let days = daily("2025-01-01", "2025-01-10") + daily("2025-02-09", "2025-02-18")
        #expect(d("2025-01-10").days(to: d("2025-02-09")) == 30)
        let s = HabitStats(entryDays: days, today: d("2025-03-01"))
        #expect(s.automaticStart == d("2025-02-09"))
    }

    @Test func chosenStartOverridesAutomatic() {
        let s = HabitStats(entryDays: fixture, today: d("2026-12-15"), start: d("2026-11-28"))
        #expect(s.start == d("2026-11-28") && s.automaticStart == d("2026-12-01"))
        #expect(s.daysToFill.suffix(3).map(\.text) == ["2026-11-30", "2026-11-29", "2026-11-28"])
        #expect(s.daysToFill.count == 6 && s.state(of: d("2026-11-28")) == .toFill)
        #expect(s.state(of: d("2026-11-27")) == .beforeStart)
        // A later start leaves the days before it out; an entry before the start still shows as filled.
        let later = HabitStats(entryDays: fixture, today: d("2026-12-15"), start: d("2026-12-11"))
        #expect(later.daysToFill.map(\.text) == ["2026-12-13", "2026-12-11"])
        #expect(later.state(of: d("2026-12-04")) == .beforeStart)
        #expect(later.state(of: d("2026-12-05")) == .filled(count: 1))
        // The streaks do not depend on the start.
        #expect(later.longestStreak == 6 && later.currentStreak == 1)
    }

    @Test func futureEntriesDoNotCount() {
        let without = HabitStats(entryDays: fixture, today: d("2026-12-15"))
        let s = HabitStats(entryDays: fixture + ["2026-12-17", "2026-12-16"], today: d("2026-12-15"))
        #expect(s.state(of: d("2026-12-17")) == .filled(count: 1))
        #expect(s.currentStreak == without.currentStreak && s.longestStreak == without.longestStreak)
        #expect(s.daysToFill == without.daysToFill && s.automaticStart == without.automaticStart)
        #expect(s.crowdedDays == without.crowdedDays && s.counts[d("2026-12-17")] == 1)
        // Only future entries: no start, no streak.
        let future = HabitStats(entryDays: ["2026-12-20"], today: d("2026-12-15"))
        #expect(future.start == nil && future.currentStreak == 0 && future.longestStreak == 0)
    }

    @Test func malformedDaysAreIgnored() {
        let clean = HabitStats(entryDays: fixture, today: d("2026-12-15"))
        let s = HabitStats(entryDays: fixture + ["2026-13-01", "x", "", "2026-02-30"], today: d("2026-12-15"))
        #expect(s == clean)
        #expect(s.counts.count == clean.counts.count)
    }

    @Test func noEntries() {
        let s = HabitStats(entryDays: [], today: d("2026-12-15"))
        #expect(s.start == nil && s.automaticStart == nil)
        #expect(s.currentStreak == 0 && s.longestStreak == 0)
        #expect(s.daysToFill.isEmpty && s.crowdedDays.isEmpty)
        #expect(s.state(of: d("2026-12-14")) == .beforeStart && s.state(of: d("2026-12-15")) == .open)
        // A chosen start with no entries: every day from it to yesterday is to fill.
        let chosen = HabitStats(entryDays: [], today: d("2026-12-15"), start: d("2026-12-13"))
        #expect(chosen.daysToFill.map(\.text) == ["2026-12-14", "2026-12-13"])
    }

    /// The imported journal is about 850 entries over three years. Prints the time; asserts only the results.
    @Test func largeJournalTiming() {
        var days = daily("2023-12-22", "2023-12-31")
        for (index, day) in daily("2024-09-01", "2026-12-17").enumerated() where index % 23 != 7 {
            days.append(day)
            if index % 31 == 3 { days.append(day) }
        }
        let clock = ContinuousClock()
        var stats: HabitStats?
        let time = clock.measure {
            for _ in 0..<20 { stats = HabitStats(entryDays: days, today: d("2026-12-18")) }
        }
        print("HabitStats over \(days.count) entry days: \(time / 20) each")
        #expect(days.count > 800)
        #expect(stats?.start == d("2024-09-01") && stats?.daysToFill.isEmpty == false)
    }
}
