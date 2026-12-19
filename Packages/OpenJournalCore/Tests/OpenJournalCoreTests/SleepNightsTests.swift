import Foundation
import Testing

@testable import OpenJournalCore

@Suite struct SleepNightsTests {
    private let tz = TimeZone(identifier: "America/Sao_Paulo")!

    private func at(_ text: String, in zone: TimeZone? = nil) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone ?? tz
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    /// A sample on `day` (clock times "HH:mm"); an end before the start rolls to the next day.
    private func s(_ stage: SleepStage, _ start: String, _ end: String, on day: String) -> SleepSample {
        let from = at("\(day) \(start)")
        var to = at("\(day) \(end)")
        if to <= from { to = to.addingTimeInterval(86_400) }
        return SleepSample(stage: stage, start: from, end: to)
    }

    private var stagedNight: [SleepSample] {
        [
            s(.core, "23:40", "02:00", on: "2026-12-18"),
            s(.deep, "02:00", "03:00", on: "2026-12-19"),
            s(.rem, "03:00", "04:00", on: "2026-12-19"),
            s(.awake, "04:00", "04:10", on: "2026-12-19"),
            s(.core, "04:10", "07:05", on: "2026-12-19"),
        ]
    }

    @Test func nightFromStages() throws {
        let night = try #require(SleepNights.night(endingOn: "2026-12-19", samples: stagedNight, timeZone: tz))
        #expect(night.asleep == 26_100)
        #expect(night.bedtime == at("2026-12-18 23:40"))
        #expect(night.wake == at("2026-12-19 07:05"))
        #expect(night.deep == 3_600)
        #expect(night.rem == 3_600)
        #expect(night.core == 18_900)
    }

    @Test func overlappingSourcesCountOnce() throws {
        let samples =
            stagedNight + [
                s(.unspecified, "23:30", "07:00", on: "2026-12-18"),
                s(.inBed, "23:00", "07:30", on: "2026-12-18"),
            ]
        let night = try #require(SleepNights.night(endingOn: "2026-12-19", samples: samples, timeZone: tz))
        #expect(night.asleep == 27_300)
        #expect(night.bedtime == at("2026-12-18 23:30"))
        #expect(night.wake == at("2026-12-19 07:05"))
        #expect(night.deep == 3_600)
        #expect(night.rem == 3_600)
        #expect(night.core == 18_900)
    }

    @Test func nightWithoutStages() throws {
        let samples = [s(.unspecified, "00:10", "06:40", on: "2026-12-19")]
        let night = try #require(SleepNights.night(endingOn: "2026-12-19", samples: samples, timeZone: tz))
        #expect(night.asleep == 23_400)
        #expect(night.deep == nil)
        #expect(night.rem == nil)
        #expect(night.core == nil)
    }

    @Test func nightWindowEdges() {
        let window = SleepNights.window(endingOn: "2026-12-19", timeZone: tz)
        #expect(window == DateInterval(start: at("2026-12-18 18:00"), end: at("2026-12-19 12:00")))
        #expect(SleepNights.window(endingOn: "2026-02-30", timeZone: tz) == nil)

        func asleep(startingAt text: String) -> TimeInterval? {
            let start = at(text)
            let sample = SleepSample(stage: .core, start: start, end: start.addingTimeInterval(3_600))
            return SleepNights.night(endingOn: "2026-12-19", samples: [sample], timeZone: tz)?.asleep
        }
        #expect(asleep(startingAt: "2026-12-19 01:30") == 3_600)
        #expect(asleep(startingAt: "2026-12-19 12:00") == nil)
        #expect(asleep(startingAt: "2026-12-18 17:59") == nil)
        #expect(asleep(startingAt: "2026-12-18 18:00") == 3_600)

        let inBedOnly = [s(.inBed, "23:00", "07:00", on: "2026-12-18"), s(.awake, "02:00", "02:30", on: "2026-12-19")]
        #expect(SleepNights.night(endingOn: "2026-12-19", samples: inBedOnly, timeZone: tz) == nil)
        #expect(SleepNights.night(inBedOnly) == nil)
    }

    @Test func nightsByDay() {
        let samples = [
            s(.core, "23:00", "06:00", on: "2026-12-16"),
            s(.core, "22:30", "06:30", on: "2026-12-17"),
            s(.core, "23:30", "05:30", on: "2026-12-18"),
        ]
        let days = ["2026-12-17", "2026-12-18", "2026-12-19"]
        let result = SleepNights.nights(endingOn: days, samples: samples, timeZone: tz)
        #expect(Set(result.keys) == ["2026-12-17", "2026-12-18", "2026-12-19"])
        #expect(result["2026-12-17"]?.asleep == 25_200)
        #expect(result["2026-12-18"]?.asleep == 28_800)
        #expect(result["2026-12-19"]?.asleep == 21_600)

        let sparse = SleepNights.nights(endingOn: ["2026-12-17", "2026-12-20"], samples: samples, timeZone: tz)
        #expect(Set(sparse.keys) == ["2026-12-17"])
        #expect(sparse["2026-12-20"] == nil)
    }

    @Test func dstNightUsesRealDuration() throws {
        let ny = TimeZone(identifier: "America/New_York")!
        let sample = SleepSample(
            stage: .core, start: at("2026-03-07 23:00", in: ny), end: at("2026-03-08 07:00", in: ny))
        let night = try #require(SleepNights.night(endingOn: "2026-03-08", samples: [sample], timeZone: ny))
        #expect(night.asleep == 25_200)
    }

    @Test func noTrendBelowSevenDays() {
        #expect(DayBaseline.median([1, 2, 3, 4, 5, 6]) == nil)
        #expect(DayBaseline.median([1, 2, 3, 4, 5, 6, 7]) == 4)
        #expect(DayBaseline.sleepTrend(4 * 3_600, history: Array(repeating: 8 * 3_600, count: 6)) == nil)
        #expect(DayBaseline.hrvTrend(10, history: Array(repeating: 50, count: 6)) == nil)
        #expect(DayBaseline.restingTrend(90, history: Array(repeating: 60, count: 6)) == nil)
    }

    @Test func noHRVTrendWithoutAPositiveUsual() {
        #expect(DayBaseline.hrvTrend(10, history: Array(repeating: 0, count: 10)) == nil)
        #expect(DayBaseline.hrvTrend(10, history: Array(repeating: -5, count: 10)) == nil)
    }

    @Test func trendRules() {
        let hour: TimeInterval = 3_600
        let sleep = Array(repeating: 8 * hour, count: 10)
        #expect(DayBaseline.sleepTrend(7.5 * hour, history: sleep) == .lower)
        #expect(DayBaseline.sleepTrend(7.5 * hour + 60, history: sleep) == nil)
        #expect(DayBaseline.sleepTrend(8.5 * hour, history: sleep) == .higher)

        let hrv = Array(repeating: 50.0, count: 10)
        #expect(DayBaseline.hrvTrend(42.5, history: hrv) == .lower)
        #expect(DayBaseline.hrvTrend(42.6, history: hrv) == nil)
        #expect(DayBaseline.hrvTrend(57.5, history: hrv) == .higher)

        let resting = Array(repeating: 60.0, count: 10)
        #expect(DayBaseline.restingTrend(63, history: resting) == .higher)
        #expect(DayBaseline.restingTrend(62.9, history: resting) == nil)
        #expect(DayBaseline.restingTrend(57, history: resting) == .lower)

        #expect(DayBaseline.median([3, 1, 2, 10, 9, 4, 5, 6]) == 4.5)
        #expect(DayBaseline.median([1, 2, 3, 4, 5, 6, 7, .nan]) == 4)
        #expect(DayBaseline.median([1, 2, 3, 4, 5, 6, .nan, .infinity]) == nil)
    }

    @Test func daysBefore() {
        #expect(DayBaseline.days(before: "2026-03-02", count: 3) == ["2026-03-01", "2026-02-28", "2026-02-27"])
        #expect(DayBaseline.days(before: "x", count: 3) == [])
    }
}
