import Foundation
import Testing

@testable import OpenJournalCore

@Suite struct StressEstimateTests {
    private let day = "2026-12-19"
    private let tz = TimeZone(identifier: "America/Sao_Paulo")!
    private let hour: TimeInterval = 3_600
    private let minus = "\u{2212}"

    private func at(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = tz
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    /// The 30 days before `day`, newest first.
    private var before: [String] { DayBaseline.days(before: day, count: 30) }

    /// `values` on the days before `day` (newest first), and `today` on the day itself.
    private func series(_ values: [Double], today: Double? = nil) -> [String: Double] {
        var result: [String: Double] = [:]
        for (day, value) in zip(before, values) { result[day] = value }
        if let today { result[day] = today }
        return result
    }

    /// 30 days that alternate between `low` and `high`: the median is their middle, the MAD half their gap.
    private func alternating(_ low: Double, _ high: Double, today: Double? = nil) -> [String: Double] {
        series((0..<30).map { $0.isMultiple(of: 2) ? low : high }, today: today)
    }

    /// Every factor has a spread above its floor, and the day sits on the usual value of each. All the numbers are
    /// exact in binary, so the score of this day is exactly 0.
    private func usualDay() -> StressInputs {
        StressInputs(
            hrv: alternating(45, 55, today: 50),
            resting: alternating(58, 62, today: 60),
            asleep: alternating(7 * hour, 8 * hour, today: 7.5 * hour),
            wristTemperature: alternating(35.0, 35.5, today: 35.25),
            breathing: alternating(14, 15, today: 14.5))
    }

    private func estimate(_ inputs: StressInputs) -> StressEstimate {
        StressModel.estimate(day: day, inputs: inputs)
    }

    private func level(_ inputs: StressInputs) -> StressLevel? {
        switch estimate(inputs) {
        case .level(let level, _, _, _): level
        default: nil
        }
    }

    private func factors(_ inputs: StressInputs) -> [StressFactor] {
        switch estimate(inputs) {
        case .level(_, let factors, _, _): factors
        default: []
        }
    }

    // MARK: Review focus 1

    @Test func fourteenDayMinimum() {
        let thirteen = series(Array(repeating: 50, count: 13), today: 30)
        #expect(estimate(StressInputs(hrv: thirteen)) == .notEnoughData(hrvDays: 13))
        // Fewer than 14 days wins over a day without HRV.
        #expect(estimate(StressInputs(hrv: series(Array(repeating: 50, count: 13)))) == .notEnoughData(hrvDays: 13))

        // Days outside the 30 days before, the day itself and values that are not finite never count.
        var outside = thirteen
        for offset in [-31, -40, 1, 2] { outside[d(day).adding(days: offset).text] = 50 }
        outside[before[20]] = .nan
        outside[before[21]] = .infinity
        #expect(estimate(StressInputs(hrv: outside)) == .notEnoughData(hrvDays: 13))

        // Many days of the other factors do not make up for HRV.
        var others = usualDay()
        others.hrv = thirteen
        #expect(estimate(others) == .notEnoughData(hrvDays: 13))

        #expect(level(StressInputs(hrv: series(Array(repeating: 50, count: 14), today: 50))) == .normal)
        #expect(StressModel.estimate(day: "2026-02-30", inputs: usualDay()) == .notEnoughData(hrvDays: 0))
    }

    @Test func baselineSpansTheDaysWithHRV() {
        var hrv: [String: Double] = [day: 50]
        for index in 2...15 { hrv[before[index]] = index.isMultiple(of: 2) ? 45 : 55 }
        guard case .level(_, _, let from, let to) = estimate(StressInputs(hrv: hrv)) else {
            Issue.record("no level")
            return
        }
        #expect(from == before[15])
        #expect(to == before[2])
        #expect(from == "2026-12-03")
        #expect(to == "2026-12-16")
    }

    // MARK: Levels

    @Test func levelsFromHRVAlone() {
        func hrv(_ today: Double) -> StressInputs { StressInputs(hrv: alternating(45, 55, today: today)) }
        #expect(level(hrv(50)) == .normal)
        #expect(level(hrv(47)) == .normal)
        #expect(level(hrv(43)) == .elevated)
        #expect(level(hrv(20)) == .high)
        #expect(level(hrv(60)) == .low)

        let factors = self.factors(hrv(20))
        #expect(factors.map(\.kind) == [.hrv])
        #expect(factors.first?.usual == 50)
        #expect(factors.first?.value == 20)
        #expect(factors.first?.z == 3)
        #expect(self.factors(hrv(200)).first?.z == -3)

        #expect(StressModel.level(score: -0.51) == .low)
        #expect(StressModel.level(score: -0.5) == .normal)
        #expect(StressModel.level(score: 0.74) == .normal)
        #expect(StressModel.level(score: 0.75) == .elevated)
        #expect(StressModel.level(score: 1.49) == .elevated)
        #expect(StressModel.level(score: 1.5) == .high)
        #expect(StressLevel.allCases.map(\.title) == ["Low", "Normal", "Elevated", "High"])
    }

    @Test func spreadHasAFloor() {
        // The same HRV every day: the MAD is 0, so the floor (3 ms) is the spread. 1.5 ms below is z 0.5.
        let flat = StressInputs(hrv: series(Array(repeating: 50, count: 30), today: 48.5))
        #expect(factors(flat).first?.z == 0.5)
        // 1.4826 x MAD: 45/55 have a MAD of 5.
        let factor = factors(StressInputs(hrv: alternating(45, 55, today: 40))).first
        #expect(abs((factor?.z ?? 0) - 10 / (1.4826 * 5)) < 1e-12)
    }

    @Test func eachFactorMovesTheScore() {
        let usual = usualDay()
        #expect(StressModel.score(factors(usual)) == 0)
        #expect(level(usual) == .normal)
        #expect(factors(usual).map(\.kind) == [.hrv, .resting, .sleep, .wristTemperature, .breathing])

        let moreStress: [(StressFactorKind, WritableKeyPath<StressInputs, [String: Double]>, Double)] = [
            (.hrv, \.hrv, 40),
            (.resting, \.resting, 66),
            (.sleep, \.asleep, 6.5 * hour),
            (.wristTemperature, \.wristTemperature, 35.75),
            (.breathing, \.breathing, 16.5),
        ]
        for (kind, path, value) in moreStress {
            var inputs = usual
            inputs[keyPath: path][day] = value
            let factors = self.factors(inputs)
            #expect((factors.first { $0.kind == kind }?.z ?? 0) > 0, "\(kind)")
            #expect(StressModel.score(factors) > 0, "\(kind)")
            #expect(factors.filter { $0.kind != kind }.allSatisfy { $0.z == 0 }, "\(kind)")
        }

        let lessStress: [(StressFactorKind, WritableKeyPath<StressInputs, [String: Double]>, Double)] = [
            (.hrv, \.hrv, 60),
            (.resting, \.resting, 54),
            (.sleep, \.asleep, 8.5 * hour),
            (.wristTemperature, \.wristTemperature, 34.75),
            (.breathing, \.breathing, 12.5),
        ]
        for (kind, path, value) in lessStress {
            var inputs = usual
            inputs[keyPath: path][day] = value
            let factors = self.factors(inputs)
            #expect((factors.first { $0.kind == kind }?.z ?? 0) < 0, "\(kind)")
            #expect(StressModel.score(factors) < 0, "\(kind)")
        }

        // The weights: HRV 0.5, resting 0.2, sleep 0.15, temperature 0.075, breathing 0.075, over the factors
        // present.
        let mixed = [
            StressFactor(kind: .hrv, value: 0, usual: 0, z: 2, text: ""),
            StressFactor(kind: .resting, value: 0, usual: 0, z: 1, text: ""),
            StressFactor(kind: .sleep, value: 0, usual: 0, z: -1, text: ""),
            StressFactor(kind: .wristTemperature, value: 0, usual: 0, z: 3, text: ""),
            StressFactor(kind: .breathing, value: 0, usual: 0, z: -3, text: ""),
        ]
        #expect(abs(StressModel.score(mixed) - (1.0 + 0.2 - 0.15 + 0.225 - 0.225)) < 1e-12)
        #expect(abs(StressModel.score(Array(mixed.prefix(2))) - (1.0 + 0.2) / 0.7) < 1e-12)
    }

    // MARK: The reason that drives the level

    /// The tile's reason is the factor with the largest weight x z in the level's direction, not always HRV.
    @Test func leadingFactorDrivesTheLevel() throws {
        // HRV is 5% low (z 0.34, "as usual"), but resting heart rate (+6 bpm, z 2.02) and sleep (1 h 30 min less,
        // z 2.02) make the day Elevated: resting heart rate adds the most (0.2 x 2.02 against 0.15 x 2.02 and 0.5 x
        // 0.34).
        var inputs = usualDay()
        inputs.hrv = alternating(45, 55, today: 47.5)
        inputs.resting = alternating(58, 62, today: 66)
        inputs.asleep = alternating(7 * hour, 8 * hour, today: 6 * hour)
        let elevated = estimate(inputs)
        #expect(level(inputs) == .elevated)
        #expect(factors(inputs).first?.text == "HRV as usual")
        let leading = try #require(StressModel.leadingFactor(elevated))
        #expect(leading.text != "HRV as usual")
        #expect(leading.kind == .resting)
        #expect(leading.text == "resting heart rate +6 bpm")

        // Low: the most negative part. HRV 6% high (z -0.40) and 2 h more sleep (z -2.70): sleep adds the most.
        var calm = usualDay()
        calm.hrv = alternating(45, 55, today: 53)
        calm.asleep = alternating(7 * hour, 8 * hour, today: 9.5 * hour)
        #expect(level(calm) == .low)
        #expect(StressModel.leadingFactor(estimate(calm))?.text == "slept 9 h 30 min, 2 h more than usual")

        // Normal keeps the HRV reason, even when another factor moved more.
        var normal = usualDay()
        normal.resting[day] = 63
        #expect(level(normal) == .normal)
        #expect(StressModel.leadingFactor(estimate(normal))?.kind == .hrv)

        // High from HRV alone: HRV.
        #expect(StressModel.leadingFactor(estimate(StressInputs(hrv: alternating(45, 55, today: 20))))?.kind == .hrv)

        // High where resting heart rate adds more than HRV (0.2 x 3 against 0.5 x 1).
        let high = StressEstimate.level(
            .high,
            factors: [
                StressFactor(kind: .hrv, value: 0, usual: 0, z: 1, text: "hrv"),
                StressFactor(kind: .resting, value: 0, usual: 0, z: 3, text: "resting"),
                StressFactor(kind: .sleep, value: 0, usual: 0, z: 3, text: "sleep"),
                StressFactor(kind: .wristTemperature, value: 0, usual: 0, z: 3, text: "temperature"),
                StressFactor(kind: .breathing, value: 0, usual: 0, z: 3, text: "breathing"),
            ],
            baselineFrom: "2026-11-19", baselineTo: "2026-12-18")
        #expect(StressModel.leadingFactor(high)?.text == "resting")

        #expect(StressModel.leadingFactor(.noHRVForDay) == nil)
        #expect(StressModel.leadingFactor(.notEnoughData(hrvDays: 13)) == nil)
    }

    // MARK: Review focus 3

    @Test func missingFactors() {
        let usual = usualDay()

        var heartOnly = usual
        heartOnly.asleep = [:]
        heartOnly.wristTemperature = [:]
        heartOnly.breathing = [:]
        #expect(level(heartOnly) == .normal)
        #expect(factors(heartOnly).map(\.kind) == [.hrv, .resting])

        #expect(factors(StressInputs(hrv: usual.hrv)).map(\.kind) == [.hrv])

        // A factor without a value for the day, or with fewer than 7 days of history, is left out.
        var partial = usual
        partial.asleep[day] = nil
        partial.resting[day] = .nan
        partial.wristTemperature = series(Array(repeating: 35, count: 6), today: 36)
        partial.breathing = series(Array(repeating: 14, count: 7), today: 15)
        #expect(factors(partial).map(\.kind) == [.hrv, .breathing])

        var noHRV = usual
        noHRV.hrv[day] = nil
        #expect(estimate(noHRV) == .noHRVForDay)
        noHRV.hrv[day] = .nan
        #expect(estimate(noHRV) == .noHRVForDay)
    }

    // MARK: Review focus 2

    @Test func outlierDoesNotMoveBaseline() {
        let plain = alternating(45, 55, today: 48)
        var odd = plain
        odd[before[1]] = 150  // one day at 3x the usual 50
        #expect(plain[before[1]] == 55)

        let factor = factors(StressInputs(hrv: odd)).first
        #expect(factor?.usual == 50)
        #expect(level(StressInputs(hrv: odd)) == .normal)
        #expect(estimate(StressInputs(hrv: odd)) == estimate(StressInputs(hrv: plain)))

        var oddResting = usualDay()
        oddResting.resting[before[3]] = 180
        #expect(factors(oddResting).first { $0.kind == .resting }?.usual == 60)
        #expect(level(oddResting) == .normal)
    }

    // MARK: Texts

    @Test func factorTexts() {
        func text(_ kind: StressFactorKind, _ value: Double, _ usual: Double) -> String {
            StressModel.text(kind, value: value, usual: usual)
        }
        #expect(text(.hrv, 39, 50) == "HRV 22% below your normal")
        #expect(text(.hrv, 55, 50) == "HRV 10% above your normal")
        #expect(text(.hrv, 48, 50) == "HRV as usual")
        #expect(text(.hrv, 52.5, 50) == "HRV as usual")
        #expect(text(.hrv, 47, 50) == "HRV 6% below your normal")

        #expect(text(.resting, 66, 60) == "resting heart rate +6 bpm")
        #expect(text(.resting, 57, 60) == "resting heart rate \(minus)3 bpm")
        #expect(text(.resting, 58, 60) == "resting heart rate \(minus)2 bpm")
        #expect(text(.resting, 61, 60) == "resting heart rate as usual")
        #expect(text(.resting, 59.2, 60) == "resting heart rate as usual")

        #expect(text(.sleep, 5 * hour + 600, 6 * hour + 600) == "slept 5 h 10 min, 1 h less than usual")
        #expect(text(.sleep, 8 * hour, 7 * hour + 35 * 60) == "slept 8 h, 25 min more than usual")
        #expect(text(.sleep, 7.5 * hour, 7.5 * hour + 600) == "slept 7 h 30 min, as usual")
        #expect(text(.sleep, 7.5 * hour, 7.75 * hour) == "slept 7 h 30 min, as usual")
        #expect(text(.sleep, 7.5 * hour, 7.75 * hour + 60) == "slept 7 h 30 min, 16 min less than usual")
        #expect(text(.sleep, 6 * hour, 8 * hour + 20 * 60) == "slept 6 h, 2 h 20 min less than usual")

        #expect(text(.wristTemperature, 35.75, 35.35) == "wrist temperature +0.4 °C")
        #expect(text(.wristTemperature, 35.0, 35.3) == "wrist temperature \(minus)0.3 °C")
        #expect(text(.wristTemperature, 36.6, 35.25) == "wrist temperature +1.4 °C")
        #expect(text(.wristTemperature, 35.27, 35.25) == "wrist temperature as usual")

        #expect(text(.breathing, 15.7, 14.5) == "breathing rate +1.2 per minute")
        #expect(text(.breathing, 13.7, 14.5) == "breathing rate \(minus)0.8 per minute")
        #expect(text(.breathing, 14.5, 14.5) == "breathing rate as usual")

        // The minus sign is U+2212, never the hyphen.
        #expect(!text(.resting, 57, 60).contains("-"))
        #expect(!text(.wristTemperature, 35.0, 35.3).contains("-"))

        // The estimate's factors carry the same texts.
        var inputs = usualDay()
        inputs.hrv[day] = 39
        inputs.resting[day] = 66
        inputs.asleep[day] = 6.5 * hour
        inputs.wristTemperature[day] = 35.75
        inputs.breathing[day] = 16
        #expect(
            factors(inputs).map(\.text) == [
                "HRV 22% below your normal",
                "resting heart rate +6 bpm",
                "slept 6 h 30 min, 1 h less than usual",
                "wrist temperature +0.5 °C",
                "breathing rate +1.5 per minute",
            ])
    }

    @Test func extraText() {
        let estimate = StressEstimate.level(
            .elevated,
            factors: [
                StressFactor(kind: .hrv, value: 39, usual: 50, z: 1.5, text: "HRV 22% below your normal"),
                StressFactor(kind: .resting, value: 66, usual: 60, z: 2, text: "resting heart rate +6 bpm"),
                StressFactor(
                    kind: .sleep, value: 5 * hour + 600, usual: 5.5 * hour, z: 0.4,
                    text: "slept 5 h 10 min, as usual"),
                StressFactor(kind: .wristTemperature, value: 35.6, usual: 35.2, z: 1, text: ""),
                StressFactor(kind: .breathing, value: 16, usual: 15, z: 1, text: ""),
            ],
            baselineFrom: "2026-11-19", baselineTo: "2026-12-18")
        #expect(
            StressModel.extra(estimate)
                == Extra(kind: "stress", text: "Elevated · HRV \(minus)22% · resting HR +6 bpm · sleep 5 h 10 min"))

        // The same from the estimate: HRV, resting heart rate and sleep, in this order; no temperature or breathing.
        var inputs = usualDay()
        inputs.hrv[day] = 39
        inputs.resting[day] = 66
        inputs.asleep = alternating(5 * hour, 6 * hour, today: 5 * hour + 600)
        let real = StressModel.estimate(day: day, inputs: inputs)
        #expect(level(inputs) == .elevated)
        #expect(
            StressModel.extra(real)?.text == "Elevated · HRV \(minus)22% · resting HR +6 bpm · sleep 5 h 10 min")

        // Only the parts present; a rise has "+", no change has no sign.
        let hrvOnly = StressModel.estimate(day: day, inputs: StressInputs(hrv: alternating(45, 55, today: 55)))
        #expect(StressModel.extra(hrvOnly) == Extra(kind: "stress", text: "Low · HRV +10%"))
        let flat = StressModel.estimate(day: day, inputs: StressInputs(hrv: alternating(45, 55, today: 50)))
        #expect(StressModel.extra(flat)?.text == "Normal · HRV 0%")

        #expect(StressModel.extra(.notEnoughData(hrvDays: 3)) == nil)
        #expect(StressModel.extra(.noHRVForDay) == nil)
    }

    // MARK: Per-day values

    /// The day and the 30 days before, newest first.
    private var allDays: [String] { [day] + before }

    /// The night that ends on `day`: 23:00 the evening before to 07:00, all asleep.
    private func night(endingOn day: String) -> SleepNight {
        let evening = d(day).adding(days: -1).text
        return SleepNight(asleep: 8 * hour, bedtime: at("\(evening) 23:00"), wake: at("\(day) 07:00"))
    }

    /// One sample of `value` at `time` ("HH:mm") on each of `days`.
    private func daily(_ days: some Sequence<String>, at time: String, _ value: Double) -> [(Date, Double)] {
        days.map { (at("\($0) \(time)"), value) }
    }

    private func hrv(_ samples: [(Date, Double)], nights: [String: SleepNight]) -> [String: Double] {
        StressModel.hrvPerDay(samples: samples, nights: nights, day: day, timeZone: tz)
    }

    /// Sleep mode: the day has HRV while asleep and so do at least 14 of the 30 days before. Every day's HRV then comes
    /// from its night only (bedtime and wake included): the daytime samples never count, and a day without HRV in its
    /// night has none.
    @Test func hrvSleepModeUsesOnlyNights() {
        var nights: [String: SleepNight] = [:]
        for day in allDays { nights[day] = night(endingOn: day) }
        let history = Array(before.prefix(20))
        let samples =
            daily(history, at: "03:00", 60) + daily(allDays, at: "14:00", 30)
            + [
                (at("2026-12-18 23:00"), 38),  // the day's bedtime
                (at("2026-12-19 04:00"), .nan),
                (at("2026-12-19 07:00"), 44),  // the day's wake
            ]
        let values = hrv(samples, nights: nights)
        #expect(values[day] == 41)
        #expect(history.allSatisfy { values[$0] == 60 })
        #expect(values.count == 21)
    }

    /// A night without the Watch: the day has only daytime samples, lower than the night's. Against a history of
    /// nights that read "below your normal" before. Now the day is in day mode when at least 14 of the 30 days before
    /// have HRV while awake (every day from its waking hours, like with like); else it has no HRV.
    @Test func nightWithoutTheWatchIsNotBelowNormal() {
        var nights: [String: SleepNight] = [:]
        for day in before { nights[day] = night(endingOn: day) }
        let nightly = daily(before, at: "03:00", 60)
        let today = daily([day], at: "14:00", 40) + daily([day], at: "18:00", 40)

        // The Watch is worn day and night on the days before: day mode, every day from its waking hours.
        let worn = nightly + daily(before, at: "14:00", 40) + today
        let dayMode = hrv(worn, nights: nights)
        #expect(dayMode.count == 31)
        #expect(dayMode.values.allSatisfy { $0 == 40 })
        let estimate = StressModel.estimate(day: day, inputs: StressInputs(hrv: dayMode))
        guard case .level(.normal, let factors, _, _) = estimate else {
            Issue.record("not Normal: \(estimate)")
            return
        }
        #expect(factors.first?.text == "HRV as usual")

        // The iPhone records the night without HRV: the same.
        nights[day] = night(endingOn: day)
        #expect(hrv(worn, nights: nights) == dayMode)

        // HRV only while asleep on the days before: sleep mode, and the day has no HRV.
        let sleepOnly = hrv(nightly + today, nights: nights)
        #expect(sleepOnly[day] == nil)
        #expect(sleepOnly.count == 30)
        #expect(StressModel.estimate(day: day, inputs: StressInputs(hrv: sleepOnly)) == .noHRVForDay)
    }

    /// The mode depends only on how many days have a value: sleep with HRV in the day's night and in at least 14 of
    /// the 30 nights before; else day mode with at least 14 days of waking HRV before; else sleep with at least 14
    /// nights (the day then has none); else the mode with more days, day mode on a tie. Days outside the 30 days before
    /// never count, and the order of the samples changes nothing.
    @Test func hrvModeSwitchIsDeterministic() {
        func values(_ days: some Sequence<String>, today: Double? = nil) -> [String: Double] {
            var result = Dictionary(uniqueKeysWithValues: days.map { ($0, 50.0) })
            if let today { result[day] = today }
            return result
        }
        func mode(asleep: [String: Double], awake: [String: Double]) -> HRVMode {
            StressModel.hrvMode(asleep: asleep, awake: awake, day: day)
        }
        let all = values(before)
        #expect(mode(asleep: values(before.prefix(14), today: 40), awake: all) == .sleep)
        #expect(mode(asleep: values(before.prefix(13), today: 40), awake: all) == .day)
        #expect(mode(asleep: values(before.prefix(13), today: 40), awake: values(before.prefix(14))) == .day)
        #expect(mode(asleep: all, awake: values(before.prefix(14), today: 40)) == .day)
        #expect(mode(asleep: all, awake: values(before.prefix(13), today: 40)) == .sleep)
        #expect(mode(asleep: values(before.prefix(12), today: 40), awake: values(before.prefix(10))) == .sleep)
        #expect(mode(asleep: values(before.prefix(10), today: 40), awake: values(before.prefix(12))) == .day)
        #expect(mode(asleep: values(before.prefix(5), today: 40), awake: values(before.prefix(5))) == .day)
        let outside = [-31, -40, 1, 2].map { d(day).adding(days: $0).text }
        #expect(mode(asleep: values(before.prefix(13) + outside, today: 40), awake: all) == .day)

        // Through the samples: the day's night and 14 nights before give sleep mode, 13 give day mode.
        var nights: [String: SleepNight] = [:]
        for day in allDays { nights[day] = night(endingOn: day) }
        let daytime = daily(allDays, at: "14:00", 40)
        let fourteen = daily([day] + before.prefix(14), at: "03:00", 60) + daytime
        #expect(hrv(fourteen, nights: nights)[day] == 60)
        #expect(hrv(fourteen, nights: nights).count == 15)
        #expect(hrv(fourteen.reversed(), nights: nights) == hrv(fourteen, nights: nights))
        let thirteen = daily([day] + before.prefix(13), at: "03:00", 60) + daytime
        #expect(hrv(thirteen, nights: nights)[day] == 40)
        #expect(hrv(thirteen, nights: nights).count == 31)
        #expect(hrv(thirteen.reversed(), nights: nights) == hrv(thirteen, nights: nights))

        // Too few days either way: the estimate counts the days of the mode with more.
        let few = daily([day] + before.prefix(10), at: "03:00", 60) + daily(before.prefix(12), at: "14:00", 40)
        #expect(
            StressModel.estimate(day: day, inputs: StressInputs(hrv: hrv(few, nights: nights)))
                == .notEnoughData(hrvDays: 12))
    }

    /// Without sleep data every day is in day mode, from all of its journal day's samples [day 05:00, day+1 05:00):
    /// the evening and the early hours of the next morning count. Samples that are not finite are dropped.
    @Test func hrvWithoutSleepUsesTheJournalDay() {
        let samples =
            daily(before, at: "14:00", 50)
            + [
                (at("2026-12-19 05:00"), 30), (at("2026-12-19 12:00"), .nan), (at("2026-12-19 22:00"), 40),
                (at("2026-12-20 04:59"), 50), (at("2026-12-20 05:00"), 90),
            ]
        let values = hrv(samples, nights: [:])
        #expect(values[day] == 40)
        #expect(values.count == 31)
        #expect(before.allSatisfy { values[$0] == 50 })
        #expect(StressModel.hrvPerDay(samples: samples, nights: [:], day: "2026-02-30", timeZone: tz).isEmpty)
    }

    @Test func nightMeansUseTheNightWindow() {
        let samples: [(Date, Double)] = [
            (at("2026-12-18 17:59"), 100),
            (at("2026-12-18 18:00"), 34),
            (at("2026-12-19 03:00"), .infinity),
            (at("2026-12-19 11:59"), 36),
            (at("2026-12-19 12:00"), 100),
            (at("2026-12-20 02:00"), 33),
        ]
        let days = ["2026-12-18", "2026-12-19", "2026-12-20", "2026-02-30"]
        let means = StressModel.nightMeans(samples: samples, days: days, timeZone: tz)
        #expect(means == ["2026-12-19": 35, "2026-12-20": 33])
    }
}
