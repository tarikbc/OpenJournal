import AppleJournalExport
import Foundation

/// Move one entry to the day its photos were taken: one day earlier or later, onto a day
/// without an entry. `strong` when the entry's own day also has two or more entries.
public struct DayMove: Equatable, Sendable {
    public let entryFile: String
    public let from: String
    public let to: String
    public let strong: Bool

    public init(entryFile: String, from: String, to: String, strong: Bool) {
        self.entryFile = entryFile
        self.from = from
        self.to = to
        self.strong = strong
    }
}

/// One entry of a `WhichOne` question, with its own day.
public struct WhichEntry: Equatable, Sendable {
    public let entryFile: String
    public let from: String

    public init(entryFile: String, from: String) {
        self.entryFile = entryFile
        self.from = from
    }
}

/// "Which one belongs to `emptyDay`?": entries next to a day without an entry, where the
/// photos do not say which one (if any) was written for it.
public struct WhichOne: Equatable, Sendable {
    public let emptyDay: String
    public let entries: [WhichEntry]

    public init(emptyDay: String, entries: [WhichEntry]) {
        self.emptyDay = emptyDay
        self.entries = entries
    }
}

public enum DateProposal: Equatable, Sendable {
    case move(DayMove)
    case which(WhichOne)

    /// The entry files the proposal is about.
    public var entryFiles: [String] {
        switch self {
        case .move(let m): return [m.entryFile]
        case .which(let w): return w.entries.map(\.entryFile)
        }
    }
}

/// Day fixes for Apple Journal's wrong dates (an entry written after midnight gets the next
/// day; the day before is then empty), from the days the entry's photos were taken.
public enum DateProposals {
    static let timeMethods: Set<MatchMethod> = [
        .time, .timeAndPicture, .timeShifted, .timeShiftedAndPicture,
    ]
    /// Time zones lie between UTC-12 and UTC+14.
    static let maxOffset: TimeInterval = 14 * 3600

    /// The most common local day of the entry's photos: the Immich day of each linked
    /// (`matched`) or suggested photo; for any other photo with a sidecar date, that date in the
    /// offset the entry's time-linked photos show (sidecar time to Immich local time). A tie
    /// that includes the entry's own day gives that day; any other tie, or no photo, gives nil.
    static func photoDay(of entry: ExportEntry, results: [String: MatchResult]) -> String? {
        var seen = Set<String>()
        var items: [(asset: ExportAsset, result: MatchResult)] = []
        for asset in entry.assets {
            let key = Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)
            guard seen.insert(key).inserted, let r = results[key], r.status != .skipped else {
                continue
            }
            items.append((asset, r))
        }
        func linkedTime(_ r: MatchResult) -> String? {
            guard r.status == .matched || (r.status == .review && r.suggested != nil),
                let t = r.immichLocalDateTime, t.count >= 10
            else { return nil }
            return t
        }
        // The offset of this entry's photos, from its time-linked photos.
        var offsets: [TimeInterval: Int] = [:]
        for (asset, r) in items {
            guard r.status == .matched, let m = r.method, timeMethods.contains(m),
                let t = linkedTime(r), let wall = Days.wallClock(t), let date = asset.sidecar?.date
            else { continue }
            let offset = ((wall.timeIntervalSince(date)) / 900).rounded() * 900
            if abs(offset) <= maxOffset { offsets[offset, default: 0] += 1 }
        }
        let offset = offsets.max {
            ($0.value, -abs($0.key), $0.key) < ($1.value, -abs($1.key), $1.key)
        }?.key

        var votes: [String: Int] = [:]
        for (asset, r) in items {
            if let t = linkedTime(r) {
                votes[String(t.prefix(10)), default: 0] += 1
            } else if let offset, let date = asset.sidecar?.date {
                votes[Days.format(date.addingTimeInterval(offset)), default: 0] += 1
            }
        }
        guard let top = votes.values.max() else { return nil }
        let best = votes.filter { $0.value == top }.map(\.key)
        if best.count == 1 { return best[0] }
        return best.contains(entry.day) ? entry.day : nil
    }

    /// The proposals for an export, ordered by the day they start from.
    ///
    /// - A move when the photo day is the day before or after the entry's day and has no entry
    ///   (strong when the entry's day has two or more). Never more than one day, never onto a
    ///   day with an entry; two moves onto one empty day become one question instead.
    /// - A question for a day with two or more entries next to an empty day, when no move
    ///   starts from that day and not every entry's photos are from that day. The empty day
    ///   before is asked first; each empty day is asked once.
    public static func make(entries: [ExportEntry], results: [MatchResult]) -> [DateProposal] {
        let index = MatchStore.index(results)
        var counts: [String: Int] = [:]
        var byDay: [String: [ExportEntry]] = [:]
        for e in entries {
            counts[e.day, default: 0] += 1
            byDay[e.day, default: []].append(e)
        }
        var photoDays: [String: String] = [:]
        for e in entries { photoDays[e.sourceFile] = photoDay(of: e, results: index) }

        // Moves, grouped by the day they go to.
        var toDay: [String: [ExportEntry]] = [:]
        for e in entries {
            guard let p = photoDays[e.sourceFile], p != e.day,
                p == Days.shift(e.day, by: -1) || p == Days.shift(e.day, by: 1),
                counts[e.day, default: 0] >= 2 || counts[p, default: 0] == 0,
                counts[p, default: 0] == 0
            else { continue }
            toDay[p, default: []].append(e)
        }
        var proposals: [DateProposal] = []
        var sources = Set<String>()
        var targets = Set<String>()
        for (day, movers) in toDay {
            targets.insert(day)
            for m in movers { sources.insert(m.day) }
            if movers.count == 1 {
                let e = movers[0]
                proposals.append(
                    .move(
                        DayMove(
                            entryFile: e.sourceFile, from: e.day, to: day,
                            strong: counts[e.day, default: 0] >= 2)))
            } else {
                let list = movers.sorted { $0.sourceFile < $1.sourceFile }
                    .map { WhichEntry(entryFile: $0.sourceFile, from: $0.day) }
                proposals.append(.which(WhichOne(emptyDay: day, entries: list)))
            }
        }

        // Questions: the empty day before first, then the empty day after.
        let crowded = byDay.filter { $0.value.count >= 2 }.keys.sorted()
        var asked = Set<String>()
        for side in [-1, 1] {
            for day in crowded where !sources.contains(day) && !asked.contains(day) {
                let list = byDay[day]!
                guard !list.allSatisfy({ photoDays[$0.sourceFile] == day }) else { continue }
                let empty = Days.shift(day, by: side)
                guard counts[empty, default: 0] == 0, !targets.contains(empty) else { continue }
                targets.insert(empty)
                asked.insert(day)
                let which = list.sorted { $0.sourceFile < $1.sourceFile }
                    .map { WhichEntry(entryFile: $0.sourceFile, from: day) }
                proposals.append(.which(WhichOne(emptyDay: empty, entries: which)))
            }
        }

        func sortKey(_ p: DateProposal) -> (String, String, String) {
            switch p {
            case .move(let m): return (m.from, m.to, m.entryFile)
            case .which(let w): return (w.entries.map(\.from).min() ?? "", w.emptyDay, w.entries.first?.entryFile ?? "")
            }
        }
        return proposals.sorted { sortKey($0) < sortKey($1) }
    }
}

/// Calendar days as `yyyy-MM-dd` strings (UTC arithmetic, so no time zone moves them).
enum Days {
    private static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    static func parse(_ day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard day.count == 10, parts.count == 3 else { return nil }
        let c = DateComponents(year: parts[0], month: parts[1], day: parts[2])
        guard let date = utc.date(from: c),
            utc.dateComponents([.year, .month, .day], from: date) == c
        else { return nil }
        return date
    }

    static func format(_ date: Date) -> String {
        let p = utc.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", p.year!, p.month!, p.day!)
    }

    /// The day `by` days later (earlier when negative); the input when it is not a day.
    static func shift(_ day: String, by days: Int) -> String {
        guard let d = parse(day), let s = utc.date(byAdding: .day, value: days, to: d) else {
            return day
        }
        return format(s)
    }

    /// "Friday, Dec 18, 2026"; the input when it is not a day.
    static func label(_ day: String) -> String {
        guard let d = parse(day) else { return day }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "EEEE, MMM d, yyyy"
        return f.string(from: d)
    }

    /// "Fri, Dec 18"; the input when it is not a day.
    static func short(_ day: String) -> String {
        guard let d = parse(day) else { return day }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "EEE, MMM d"
        return f.string(from: d)
    }

    /// An Immich `localDateTime` (local wall time with a literal `Z`) read as if it were UTC.
    static func wallClock(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: text) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text)
    }
}
