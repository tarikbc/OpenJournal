import Foundation

/// The single JSON configuration for every payload (see spec/FORMAT.md).
public enum JournalJSON {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(JournalDate.string(from: date))
        }
        return try encoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = JournalDate.date(from: text) else {
                throw DecodingError.dataCorruptedError(
                    in: container, debugDescription: "Invalid ISO 8601 date: \(text)")
            }
            return date
        }
        return try decoder.decode(type, from: data)
    }
}

/// ISO 8601 UTC dates with exactly three fractional digits and `Z`.
enum JournalDate {
    private static let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let withoutFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    /// Rounds to the nearest millisecond. Whole seconds are formatted by the style and the
    /// fraction is appended by hand, because a Date is a Double and the style would floor 0.123 to 0.122.
    static func string(from date: Date) -> String {
        let totalMillis = Int64((date.timeIntervalSince1970 * 1000).rounded())
        var seconds = totalMillis / 1000
        var millis = totalMillis % 1000
        if millis < 0 {
            millis += 1000
            seconds -= 1
        }
        let base = withoutFraction.format(Date(timeIntervalSince1970: TimeInterval(seconds)))
        let fraction = String(millis)
        return String(base.dropLast()) + "." + String(repeating: "0", count: 3 - fraction.count) + fraction + "Z"
    }

    static func date(from text: String) -> Date? {
        (try? withFraction.parse(text)) ?? (try? withoutFraction.parse(text))
    }
}

/// UUIDs inside payloads are lowercase canonical strings; decoding accepts either case.
enum JournalUUID {
    static func encode(_ id: UUID, to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(id.uuidString.lowercased())
    }

    static func decode(from container: SingleValueDecodingContainer) throws -> UUID {
        let text = try container.decode(String.self)
        guard let id = UUID(uuidString: text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid UUID: \(text)")
        }
        return id
    }
}
