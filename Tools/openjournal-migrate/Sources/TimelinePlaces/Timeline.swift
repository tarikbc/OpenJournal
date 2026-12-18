import Foundation

/// What kind of place a visit is.
public enum PlaceKind: String, Equatable, Hashable, Sendable {
    case home, work, other

    public init(semanticType: String?) {
        let key = (semanticType ?? "").uppercased().replacingOccurrences(of: " ", with: "_")
        switch key {
        case "HOME", "INFERRED_HOME": self = .home
        case "WORK", "INFERRED_WORK": self = .work
        default: self = .other
        }
    }
}

/// One kept visit from a Timeline export.
public struct TimelineVisit: Equatable, Hashable, Sendable {
    public var start: Date
    public var end: Date
    public var position: GeoPosition
    public var placeID: String?
    public var kind: PlaceKind
    public var probability: Double

    public init(
        start: Date, end: Date, position: GeoPosition, placeID: String?, kind: PlaceKind,
        probability: Double
    ) {
        self.start = start
        self.end = end
        self.position = position
        self.placeID = placeID
        self.kind = kind
        self.probability = probability
    }
}

/// What the reader saw and dropped. `visits == unreadable + duplicates + short + unlikely + kept`.
public struct TimelineCounts: Equatable, Sendable {
    public var files: Int
    public var segments: Int
    public var visits: Int
    public var unreadable: Int
    public var duplicates: Int
    public var short: Int
    public var unlikely: Int
    public var kept: Int

    public init(
        files: Int, segments: Int, visits: Int, unreadable: Int, duplicates: Int, short: Int,
        unlikely: Int, kept: Int
    ) {
        self.files = files
        self.segments = segments
        self.visits = visits
        self.unreadable = unreadable
        self.duplicates = duplicates
        self.short = short
        self.unlikely = unlikely
        self.kept = kept
    }

    public var line: String {
        "Timeline: \(files) files, \(visits) visits; kept \(kept) (duplicates \(duplicates), under 20 min \(short), probability under 0.5 \(unlikely), unreadable \(unreadable))."
    }
}

public enum TimelineError: Error, Equatable, Sendable {
    /// 1-based, in `--timeline` order.
    case unreadableFile(index: Int)
    case noVisits
}

public struct TimelineRead: Sendable {
    public var visits: [TimelineVisit]
    public var counts: TimelineCounts

    public init(visits: [TimelineVisit], counts: TimelineCounts) {
        self.visits = visits
        self.counts = counts
    }
}

public enum TimelineReader {
    public static let minimumDuration: TimeInterval = 1200
    public static let minimumProbability = 0.5

    public static func read(files: [URL]) throws -> TimelineRead {
        let times = TimeParser()
        var counts = TimelineCounts(
            files: files.count, segments: 0, visits: 0, unreadable: 0, duplicates: 0, short: 0,
            unlikely: 0, kept: 0)
        var kept: [TimelineVisit] = []
        var seen = Set<DuplicateKey>()

        for (offset, url) in files.enumerated() {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                let segments = decodeSegments(data)
            else { throw TimelineError.unreadableFile(index: offset + 1) }
            counts.segments += segments.count
            for segment in segments {
                // A `visit` of the wrong type (a text, a number, a list) is a visit that cannot be read.
                if segment.visitUnreadable {
                    counts.visits += 1
                    counts.unreadable += 1
                    continue
                }
                guard let raw = segment.visit else { continue }
                counts.visits += 1
                guard let visit = raw.resolve(segment: segment, times: times) else {
                    counts.unreadable += 1
                    continue
                }
                guard seen.insert(DuplicateKey(visit)).inserted else {
                    counts.duplicates += 1
                    continue
                }
                if visit.end.timeIntervalSince(visit.start) < minimumDuration {
                    counts.short += 1
                } else if visit.probability < minimumProbability {
                    counts.unlikely += 1
                } else {
                    kept.append(visit)
                }
            }
        }

        kept.sort {
            ($0.start, $0.end, $0.position.latitude, $0.position.longitude)
                < ($1.start, $1.end, $1.position.latitude, $1.position.longitude)
        }
        counts.kept = kept.count
        guard !kept.isEmpty else { throw TimelineError.noVisits }
        return TimelineRead(visits: kept, counts: counts)
    }

    private static func decodeSegments(_ data: Data) -> [RawSegment]? {
        let decoder = JSONDecoder()
        if let array = try? decoder.decode([Lenient<RawSegment>].self, from: data) {
            return array.map(\.value)
        }
        if let root = try? decoder.decode(AndroidRoot.self, from: data) {
            return root.semanticSegments.map(\.value)
        }
        return nil
    }
}

// MARK: Duplicates (Decision 10)

/// The same visit seen in two exports: same start and end (to the millisecond) and the same
/// position (to about 0.1 m).
private struct DuplicateKey: Hashable {
    let start: Int64
    let end: Int64
    let latitude: Int64
    let longitude: Int64

    init(_ visit: TimelineVisit) {
        start = Int64((visit.start.timeIntervalSince1970 * 1000).rounded())
        end = Int64((visit.end.timeIntervalSince1970 * 1000).rounded())
        latitude = Int64((visit.position.latitude * 1_000_000).rounded())
        longitude = Int64((visit.position.longitude * 1_000_000).rounded())
    }
}

// MARK: Decoding

private struct TimeParser {
    private let plain: ISO8601DateFormatter
    private let fractional: ISO8601DateFormatter

    init() {
        plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    func parse(_ text: String?) -> Date? {
        guard let text else { return nil }
        return fractional.date(from: text) ?? plain.date(from: text)
    }
}

/// An array element wrapper. `RawSegment` never throws, so one bad element never fails the file.
private struct Lenient<T: Decodable>: Decodable {
    let value: T

    init(from decoder: Decoder) throws {
        value = try T(from: decoder)
    }
}

/// A number written as a JSON number or as a numeric string. Anything else reads as absent.
private struct LenientNumber: Decodable {
    let value: Double?

    init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let number = try? single.decode(Double.self) {
            value = number.isFinite ? number : nil
        } else if let text = try? single.decode(String.self),
            let number = Double(text.trimmingCharacters(in: .whitespaces)), number.isFinite
        {
            value = number
        } else {
            value = nil
        }
    }
}

private struct AndroidRoot: Decodable {
    let semanticSegments: [Lenient<RawSegment>]
}

private struct RawSegment: Decodable {
    var startTime: String?
    var endTime: String?
    var visit: RawVisit?
    /// The `visit` key is there and not null, but it is not an object.
    var visitUnreadable = false

    enum Keys: String, CodingKey { case startTime, endTime, visit }

    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: Keys.self) else { return }
        startTime = try? c.decodeIfPresent(String.self, forKey: .startTime)
        endTime = try? c.decodeIfPresent(String.self, forKey: .endTime)
        if c.contains(.visit), (try? c.decodeNil(forKey: .visit)) == false {
            visit = try? c.decode(RawVisit.self, forKey: .visit)
            visitUnreadable = visit == nil
        }
    }
}

private struct RawVisit: Decodable {
    var probability: Double?
    var candidate: RawCandidate?

    enum Keys: String, CodingKey { case probability, topCandidate }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        probability = (try? c.decodeIfPresent(LenientNumber.self, forKey: .probability))?.value
        candidate = try? c.decodeIfPresent(RawCandidate.self, forKey: .topCandidate)
    }

    func resolve(segment: RawSegment, times: TimeParser) -> TimelineVisit? {
        guard let start = times.parse(segment.startTime), let end = times.parse(segment.endTime),
            end >= start, let position = candidate?.position
        else { return nil }
        return TimelineVisit(
            start: start, end: end, position: position, placeID: candidate?.placeID,
            kind: PlaceKind(semanticType: candidate?.semanticType),
            probability: probability ?? candidate?.probability ?? 0)
    }
}

private struct RawCandidate: Decodable {
    var placeID: String?
    var position: GeoPosition?
    var probability: Double?
    var semanticType: String?

    enum Keys: String, CodingKey {
        case placeID, placeId, placeLocation, probability, semanticType
    }

    private struct LatLng: Decodable { let latLng: String? }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        placeID =
            (try? c.decodeIfPresent(String.self, forKey: .placeID))
            ?? (try? c.decodeIfPresent(String.self, forKey: .placeId))
        probability = (try? c.decodeIfPresent(LenientNumber.self, forKey: .probability))?.value
        semanticType = try? c.decodeIfPresent(String.self, forKey: .semanticType)
        if let text = try? c.decodeIfPresent(String.self, forKey: .placeLocation) {
            position = Self.parse(text)
        } else if let object = try? c.decodeIfPresent(LatLng.self, forKey: .placeLocation) {
            position = object.latLng.flatMap(Self.parse)
        }
    }

    /// `geo:<lat>,<lng>` or `<lat>°, <lng>°`.
    private static func parse(_ text: String) -> GeoPosition? {
        var body = text.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("geo:") { body.removeFirst(4) }
        body = body.replacingOccurrences(of: "°", with: "")
        let parts = body.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
            let lat = Double(parts[0].trimmingCharacters(in: .whitespaces)),
            let lng = Double(parts[1].trimmingCharacters(in: .whitespaces)),
            lat.isFinite, lng.isFinite, abs(lat) <= 90, abs(lng) <= 180
        else { return nil }
        return GeoPosition(latitude: lat, longitude: lng)
    }
}
