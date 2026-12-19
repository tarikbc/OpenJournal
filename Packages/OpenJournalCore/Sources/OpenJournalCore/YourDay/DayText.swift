import Foundation

/// The short texts of the "Your day" card, in the user's locale.
public enum DayText {
    /// Whole minutes, rounded, at least 1 for any positive time: under 60 "N min", else "H h" plus " M min" when M
    /// is more than 0. Nil for zero, a negative time or a number that is not finite. The same rule as the Apple
    /// Journal import.
    public static func duration(_ seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds > 0, seconds < 1e9 else { return nil }
        let minutes = max(1, Int((seconds / 60).rounded()))
        if minutes < 60 { return "\(minutes) min" }
        let rest = minutes % 60
        return rest > 0 ? "\(minutes / 60) h \(rest) min" : "\(minutes / 60) h"
    }

    /// The locale's short time of day in `timeZone`: "23:40" in en_GB, "07:05" with a leading zero.
    public static func time(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        date.formatted(
            Date.FormatStyle(locale: locale, timeZone: timeZone)
                .hour(.twoDigits(amPM: .abbreviated)).minute(.twoDigits))
    }

    /// A whole number with the locale's grouping: "8,432" in en, "8.432" in pt_BR.
    public static func count(_ value: Int, locale: Locale) -> String {
        value.formatted(IntegerFormatStyle<Int>(locale: locale))
    }

    /// From 1000 m kilometers with one decimal ("5.2 km"), else meters rounded to 10 ("800 m"). Nil for 0 or less
    /// and for a number that is not finite. Always metric.
    public static func distance(_ meters: Double, locale: Locale) -> String? {
        guard meters.isFinite, meters > 0 else { return nil }
        if meters >= 1_000 {
            let km = (meters / 1_000).formatted(FloatingPointFormatStyle<Double>(locale: locale).precision(.fractionLength(1)))
            return "\(km) km"
        }
        return "\(Int((meters / 10).rounded()) * 10) m"
    }

    /// The text on one line: line breaks and runs of white space become one space, and the ends are trimmed.
    public static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
