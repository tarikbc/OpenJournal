import Foundation

// A stress level for the journal, estimated from Apple Watch data: HRV, resting heart rate, sleep, wrist temperature
// and breathing rate, each against the person's own usual values. It is an estimate for a journal, not a medical value.

/// How stressed the day looks next to the person's usual days. An estimate for a journal, not a medical value.
public enum StressLevel: String, Sendable, Equatable, CaseIterable {
    case low, normal, elevated, high

    /// "Low", "Normal", "Elevated", "High".
    public var title: String {
        switch self {
        case .low: "Low"
        case .normal: "Normal"
        case .elevated: "Elevated"
        case .high: "High"
        }
    }
}

/// One input of the stress estimate.
public enum StressFactorKind: String, Sendable {
    case hrv, resting, sleep, wristTemperature, breathing
}

/// Where the HRV of one estimate comes from: one mode for the day and its 30 days before, never a mix.
enum HRVMode: Sendable, Equatable {
    /// Each day's HRV is the mean of its night's samples while asleep.
    case sleep
    /// Each day's HRV is the mean of its journal day's samples while awake.
    case day
}

/// How one input of the day compares with the person's usual value.
public struct StressFactor: Sendable, Equatable {
    public let kind: StressFactorKind
    /// The day's value: HRV in ms, resting heart rate in bpm, sleep in seconds asleep, wrist temperature in °C,
    /// breathing rate per minute.
    public let value: Double
    /// The usual value: the median of the days before that have a value.
    public let usual: Double
    /// How far the day is from the usual value, in spreads, signed so that "more stress" is positive (lower HRV, higher
    /// resting heart rate, less sleep, higher temperature, faster breathing), clamped to -3...3.
    public let z: Double
    /// The reason in words: "HRV 22% below your normal".
    public let text: String

    public init(kind: StressFactorKind, value: Double, usual: Double, z: Double, text: String) {
        self.kind = kind
        self.value = value
        self.usual = usual
        self.z = z
        self.text = text
    }
}

/// The per-day values the estimate reads, keyed by "yyyy-MM-dd": the day itself and the 30 days before. A day without
/// a value has no key. Nothing here is stored.
public struct StressInputs: Sendable, Equatable {
    /// HRV (SDNN) in ms: `StressModel.hrvPerDay`.
    public var hrv: [String: Double]
    /// Resting heart rate in bpm: the calendar day's value.
    public var resting: [String: Double]
    /// Time asleep in seconds: the night that ends on the day.
    public var asleep: [String: Double]
    /// Wrist temperature during sleep in °C: `StressModel.nightMeans`.
    public var wristTemperature: [String: Double]
    /// Breathing rate per minute: `StressModel.nightMeans`.
    public var breathing: [String: Double]

    public init(
        hrv: [String: Double] = [:], resting: [String: Double] = [:], asleep: [String: Double] = [:],
        wristTemperature: [String: Double] = [:], breathing: [String: Double] = [:]
    ) {
        self.hrv = hrv
        self.resting = resting
        self.asleep = asleep
        self.wristTemperature = wristTemperature
        self.breathing = breathing
    }
}

/// The stress estimate of one journal day. An estimate for a journal, not a medical value.
public enum StressEstimate: Sendable, Equatable {
    /// Fewer than `StressModel.minimumHRVDays` of the 30 days before the day have HRV: never a level.
    case notEnoughData(hrvDays: Int)
    /// Enough HRV history, but the day itself has no HRV.
    case noHRVForDay
    /// The level and its factors (HRV first, then resting heart rate, sleep, wrist temperature, breathing rate; only
    /// those with a value for the day and enough history). `baselineFrom` and `baselineTo` are the oldest and the
    /// newest of the 30 days before that have HRV.
    case level(StressLevel, factors: [StressFactor], baselineFrom: String, baselineTo: String)
}

/// The stress estimate: each factor's distance from the person's usual value (median and MAD of the 30 days before),
/// weighted into one score, and the score into a level. An estimate for a journal, not a medical value.
public enum StressModel {
    /// The fewest days with HRV, in the 30 days before, a level needs.
    public static let minimumHRVDays = 14
    /// The fewest days with a value, in the 30 days before, the other factors need to count.
    public static let minimumDays = 7
    /// The kind of the extra "Add to entry" writes.
    public static let extraKind = "stress"

    /// 1.4826 x MAD estimates the standard deviation of normal data, and one odd day does not move it.
    static let madScale = 1.4826
    /// z is clamped to -maxZ...maxZ, so one far-off value moves the score only so far. HRV at the clamp can still give
    /// High by itself (0.5 x 3 = 1.5 with the other factors as usual), and HRV alone decides the level when it is the
    /// only factor.
    static let maxZ = 3.0

    // MARK: Estimate

    /// The estimate for `day` from `inputs`, against the 30 days before `day` (`DayBaseline.days(before:count:)`).
    public static func estimate(day: String, inputs: StressInputs) -> StressEstimate {
        let before = DayBaseline.days(before: day, count: DayBaseline.days)
        let hrvDays = before.filter { finite(inputs.hrv[$0]) != nil }
        guard hrvDays.count >= minimumHRVDays, let newest = hrvDays.first, let oldest = hrvDays.last else {
            return .notEnoughData(hrvDays: hrvDays.count)
        }
        guard let hrv = factor(.hrv, values: inputs.hrv, day: day, before: before) else { return .noHRVForDay }
        let others: [(StressFactorKind, [String: Double])] = [
            (.resting, inputs.resting), (.sleep, inputs.asleep), (.wristTemperature, inputs.wristTemperature),
            (.breathing, inputs.breathing),
        ]
        let factors = [hrv] + others.compactMap { factor($0.0, values: $0.1, day: day, before: before) }
        return .level(level(score: score(factors)), factors: factors, baselineFrom: oldest, baselineTo: newest)
    }

    /// The factor of `kind` for `day`. Nil when the day has no finite value, or the days before have fewer finite
    /// values than the kind needs.
    static func factor(_ kind: StressFactorKind, values: [String: Double], day: String, before: [String])
        -> StressFactor?
    {
        guard let value = finite(values[day]) else { return nil }
        let history = before.compactMap { finite(values[$0]) }
        guard history.count >= minimumHistory(kind), let usual = DayBaseline.median(history) else { return nil }
        let mad = DayBaseline.median(history.map { abs($0 - usual) }) ?? 0
        let spread = max(madScale * mad, spreadFloor(kind))
        let raw = (value - usual) / spread * direction(kind)
        let z = raw.isNaN ? 0 : min(max(raw, -maxZ), maxZ)
        return StressFactor(kind: kind, value: value, usual: usual, z: z, text: text(kind, value: value, usual: usual))
    }

    /// The weighted mean of the factors' z (HRV 0.5, resting 0.2, sleep 0.15, temperature 0.075, breathing 0.075),
    /// over the factors present. 0 without factors.
    static func score(_ factors: [StressFactor]) -> Double {
        let total = factors.reduce(0) { $0 + weight($1.kind) }
        guard total > 0 else { return 0 }
        return factors.reduce(0) { $0 + weight($1.kind) * $1.z } / total
    }

    /// Under -0.5 Low, under 0.75 Normal, under 1.5 Elevated, else High.
    static func level(score: Double) -> StressLevel {
        if score < -0.5 { return .low }
        if score < 0.75 { return .normal }
        if score < 1.5 { return .elevated }
        return .high
    }

    /// The factor whose reason the tile shows: the one that drives the level. Elevated and High: the largest
    /// positive weight x z; Low: the most negative. Normal (or no factor that points the level's way) keeps HRV. On a
    /// tie the first in the estimate's order wins. Nil without a level.
    public static func leadingFactor(_ estimate: StressEstimate) -> StressFactor? {
        guard case .level(let level, let factors, _, _) = estimate else { return nil }
        let hrv = factors.first { $0.kind == .hrv } ?? factors.first
        let sign: Double
        switch level {
        case .elevated, .high: sign = 1
        case .low: sign = -1
        case .normal: return hrv
        }
        var leading: (factor: StressFactor, part: Double)?
        for factor in factors {
            let part = sign * weight(factor.kind) * factor.z
            if part > 0, part > leading?.part ?? 0 { leading = (factor, part) }
        }
        return leading?.factor ?? hrv
    }

    static func weight(_ kind: StressFactorKind) -> Double {
        switch kind {
        case .hrv: 0.5
        case .resting: 0.2
        case .sleep: 0.15
        case .wristTemperature, .breathing: 0.075
        }
    }

    /// The smallest spread: HRV 3 ms, resting 1 bpm, sleep 20 min, temperature 0.1 °C, breathing 0.3 per minute.
    static func spreadFloor(_ kind: StressFactorKind) -> Double {
        switch kind {
        case .hrv: 3
        case .resting: 1
        case .sleep: 1_200
        case .wristTemperature: 0.1
        case .breathing: 0.3
        }
    }

    /// +1 when a higher value is more stress, -1 when a lower value is (HRV, sleep).
    static func direction(_ kind: StressFactorKind) -> Double {
        switch kind {
        case .hrv, .sleep: -1
        case .resting, .wristTemperature, .breathing: 1
        }
    }

    static func minimumHistory(_ kind: StressFactorKind) -> Int {
        kind == .hrv ? minimumHRVDays : minimumDays
    }

    // MARK: Texts

    /// The reason in words. "As usual" within 5 % (HRV), 1 bpm (resting), 15 min (sleep), after rounding; temperature
    /// and breathing are "as usual" when the rounded difference is 0. Negative numbers have "−" (U+2212).
    static func text(_ kind: StressFactorKind, value: Double, usual: Double) -> String {
        switch kind {
        case .hrv:
            let percent = hrvPercent(value: value, usual: usual)
            if abs(percent) <= 5 { return "HRV as usual" }
            return percent < 0 ? "HRV \(-percent)% below your normal" : "HRV \(percent)% above your normal"
        case .resting:
            let bpm = whole(value - usual)
            return abs(bpm) <= 1 ? "resting heart rate as usual" : "resting heart rate \(signed(bpm)) bpm"
        case .sleep:
            let slept = "slept \(DayText.duration(value) ?? "0 min")"
            let minutes = whole((value - usual) / 60)
            if abs(minutes) <= 15 { return "\(slept), as usual" }
            let gap = DayText.duration(Double(abs(minutes)) * 60) ?? "\(abs(minutes)) min"
            return "\(slept), \(gap) \(minutes < 0 ? "less" : "more") than usual"
        case .wristTemperature:
            let tenths = whole((value - usual) * 10)
            return tenths == 0 ? "wrist temperature as usual" : "wrist temperature \(signedTenths(tenths)) °C"
        case .breathing:
            let tenths = whole((value - usual) * 10)
            return tenths == 0 ? "breathing rate as usual" : "breathing rate \(signedTenths(tenths)) per minute"
        }
    }

    /// The text of the extra "Add to entry" writes: the level's title, then HRV, resting heart rate and sleep when
    /// present ("Elevated · HRV −22% · resting HR +6 bpm · sleep 5 h 10 min"). Nil when there is no level.
    public static func extra(_ estimate: StressEstimate) -> Extra? {
        guard case .level(let level, let factors, _, _) = estimate else { return nil }
        var parts = [level.title]
        if let hrv = factors.first(where: { $0.kind == .hrv }) {
            parts.append("HRV \(signed(hrvPercent(value: hrv.value, usual: hrv.usual)))%")
        }
        if let resting = factors.first(where: { $0.kind == .resting }) {
            parts.append("resting HR \(signed(whole(resting.value - resting.usual))) bpm")
        }
        if let sleep = factors.first(where: { $0.kind == .sleep }), let asleep = DayText.duration(sleep.value) {
            parts.append("sleep \(asleep)")
        }
        return Extra(kind: extraKind, text: parts.joined(separator: " · "))
    }

    /// The HRV difference in whole percent of the usual value. 0 when the usual value is not above 0.
    private static func hrvPercent(value: Double, usual: Double) -> Int {
        usual > 0 ? whole((value - usual) / usual * 100) : 0
    }

    private static let wholeLimit = 1_000_000_000.0

    /// `x` rounded to a whole number, kept inside ±1e9 so the conversion never traps; NaN is 0.
    private static func whole(_ x: Double) -> Int {
        guard !x.isNaN else { return 0 }
        return Int(min(max(x.rounded(), -wholeLimit), wholeLimit))
    }

    /// "+6", "−3" (U+2212), "0".
    private static func signed(_ number: Int) -> String {
        if number > 0 { return "+\(number)" }
        if number < 0 { return "\u{2212}\(-number)" }
        return "0"
    }

    /// Tenths as a signed number with one decimal: 4 → "+0.4", -13 → "−1.3".
    private static func signedTenths(_ tenths: Int) -> String {
        let size = abs(tenths)
        let sign = tenths > 0 ? "+" : tenths < 0 ? "\u{2212}" : ""
        return "\(sign)\(size / 10).\(size % 10)"
    }

    // MARK: Per-day values

    /// HRV per day of `day` and the 30 days before, all from one mode (`hrvMode`), so the baseline compares like
    /// with like: in sleep mode the mean of the samples inside the asleep span (bedtime...wake, both included) of the
    /// night that ends on the day; in day mode the mean of the journal day's samples ([day 05:00, day+1 05:00) in
    /// `timeZone`) taken while awake, outside every night of `nights` (all of them without sleep data). Samples that
    /// are not finite are dropped; a day without a value in the mode has no key. Empty when `day` is not a day.
    public static func hrvPerDay(
        samples: [(Date, Double)], nights: [String: SleepNight], day: String, timeZone: TimeZone
    ) -> [String: Double] {
        guard CalendarDay(day) != nil else { return [:] }
        let days = [day] + DayBaseline.days(before: day, count: DayBaseline.days)
        let finiteSamples = samples.filter { $0.1.isFinite }
        var asleep: [String: Double] = [:]
        for day in days {
            guard let night = nights[day] else { continue }
            asleep[day] = mean(finiteSamples, where: { night.bedtime <= $0 && $0 <= night.wake })
        }
        let nightSpans = nights.values.map { (start: $0.bedtime, end: $0.wake) }
        let awakeSamples = finiteSamples.filter { sample in
            !nightSpans.contains { $0.start <= sample.0 && sample.0 <= $0.end }
        }
        var awake: [String: Double] = [:]
        for day in days {
            guard let window = DayWindows.journalDay(day, timeZone: timeZone) else { continue }
            awake[day] = mean(awakeSamples, where: { window.start <= $0 && $0 < window.end })
        }
        return hrvMode(asleep: asleep, awake: awake, day: day) == .sleep ? asleep : awake
    }

    /// The one mode of an estimate, from how many of the 30 days before `day` have a value in each: sleep when the day
    /// has HRV in its night and at least `minimumHRVDays` nights before do too; else day when at least
    /// `minimumHRVDays` days before have HRV while awake; else sleep when that many nights do (the day then has no
    /// HRV); else the mode with more days, day on a tie.
    static func hrvMode(asleep: [String: Double], awake: [String: Double], day: String) -> HRVMode {
        let before = DayBaseline.days(before: day, count: DayBaseline.days)
        let nights = before.filter { asleep[$0] != nil }.count
        let days = before.filter { awake[$0] != nil }.count
        if asleep[day] != nil, nights >= minimumHRVDays { return .sleep }
        if days >= minimumHRVDays { return .day }
        if nights >= minimumHRVDays { return .sleep }
        return nights > days ? .sleep : .day
    }

    /// The mean per day of `days` of the samples inside the night window that ends on the day ([day-1 18:00,
    /// day 12:00) in `timeZone`, `SleepNights.window(endingOn:timeZone:)`): wrist temperature and breathing rate.
    /// Samples that are not finite are dropped; a day without samples has no key.
    public static func nightMeans(samples: [(Date, Double)], days: [String], timeZone: TimeZone) -> [String: Double] {
        let finiteSamples = samples.filter { $0.1.isFinite }
        var result: [String: Double] = [:]
        for day in days {
            guard let window = SleepNights.window(endingOn: day, timeZone: timeZone) else { continue }
            if let value = mean(finiteSamples, where: { window.start <= $0 && $0 < window.end }) { result[day] = value }
        }
        return result
    }

    private static func mean(_ samples: [(Date, Double)], where isInside: (Date) -> Bool) -> Double? {
        let values = samples.filter { isInside($0.0) }.map { $0.1 }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    private static func finite(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite ? $0 : nil }
    }
}
