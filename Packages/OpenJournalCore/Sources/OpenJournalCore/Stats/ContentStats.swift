import Foundation

/// A number for one month.
public struct MonthCount: Equatable, Sendable {
    public let month: StatsMonth
    public let count: Int
}

/// The photos and videos of one month's entries.
public struct MonthMedia: Equatable, Sendable {
    public let month: StatsMonth
    /// Photos and Live Photos, also those still on the iPhone only.
    public let photos: Int
    public let videos: Int
}

/// A mood word and the entries that have it.
public struct WordCount: Equatable, Sendable {
    public let word: String
    public let count: Int
}

/// The entries of one month that have a mood word.
public struct MoodMonth: Equatable, Sendable {
    public let month: StatsMonth
    public let word: String
    public let count: Int
}

/// Places of the entries that are near each other, as one place.
public struct PlaceGroupStat: Equatable, Sendable {
    /// The best name of the group (see `ContentStats.topPlaces`), as its first entry writes it.
    public let name: String
    /// The group's first place.
    public let center: GeoPoint
    /// The entries with a place in the group, each once, oldest first.
    public let entryIDs: [UUID]
}

/// The entry with the most words.
public struct LongestEntry: Equatable, Sendable {
    public let id: UUID
    public let words: Int
}

/// An entry on today's month and day in an earlier year.
public struct PastEntry: Equatable, Sendable {
    public let id: UUID
    /// The journal day ("yyyy-MM-dd").
    public let day: String
    public let yearsAgo: Int
}

/// The content numbers of the Stats page: writing time, words, places, moods, photos and "on this day".
///
/// The counted entries are those that are not conflict copies (`conflictOf == nil`) and whose journal day is a date up
/// to today, ordered by journal day, then by `createdAt` (oldest first). `createdAt` is read only for the writing hour
/// and for that order. The values live in memory only.
public struct ContentStats: Equatable, Sendable {
    /// Below this many entries written in OpenJournal there is no usual writing hour.
    public static let minimumWrittenEntries = 7
    public static let topPlaceCount = 10
    public static let topMoodCount = 6
    /// Places within this distance (meters) of a group's first place belong to the group.
    public static let placeGroupMeters = 150.0
    /// The clock hours in the order of a writing day, 5 a.m. through 4 a.m.: a tie for the usual hour goes to the
    /// earlier hour in this order.
    public static let hourOrder: [Int] = Array(5...23) + Array(0...4)

    public let entryCount: Int
    /// 24 values, by clock hour (0 = midnight): the entries written in OpenJournal at that hour of the entry's own
    /// time zone.
    public let writingHours: [Int]
    /// The entries written in OpenJournal that have a known time zone (the sum of `writingHours`).
    public let writtenCount: Int
    /// The hour with the most entries in `writingHours`; nil while `writtenCount < minimumWrittenEntries`.
    public let usualHour: Int?
    /// The words of the bodies (`wordCount`); titles do not count.
    public let totalWords: Int
    /// `totalWords / entryCount`, rounded; 0 with no entries.
    public let averageWords: Int
    /// The entry with the most words (a tie goes to the newer entry); nil when no entry has a word.
    public let longest: LongestEntry?
    /// Each month from the first counted entry's month through today's month, oldest first; months with no entry
    /// count 0. Empty with no entries.
    public let wordsPerMonth: [MonthCount]
    /// At most `topPlaceCount` groups of places, most entries first, then by the folded name A–Z.
    public let topPlaces: [PlaceGroupStat]
    /// At most `topMoodCount` mood words, most entries first, then by the folded word A–Z. Words are compared folded
    /// (case and accents ignored, as place names) and count once per entry; a word shows as its first spelling (the
    /// oldest entry's).
    public let topMoods: [WordCount]
    /// The words of `topMoods` per month, by month, then by the folded word A–Z, each with the spelling of
    /// `topMoods`. Months with no such word are left out.
    public let moodMonths: [MoodMonth]
    /// The same months as `wordsPerMonth`.
    public let mediaPerMonth: [MonthMedia]
    /// Photos and Live Photos, also those still on the iPhone only.
    public let photoCount: Int
    public let videoCount: Int
    /// The entries on today's month and day in earlier years, newest first. On 29 February it shows the 29 February
    /// entries of earlier leap years; in other years those entries do not show (28 February shows only 28 February).
    public let onThisDay: [PastEntry]

    init(entries: [Entry], today: CalendarDay) {
        let counted = entries.enumerated()
            .compactMap { offset, entry -> Counted? in
                guard entry.conflictOf == nil, let day = CalendarDay(entry.day), day <= today else { return nil }
                return Counted(entry: entry, day: day, offset: offset)
            }
            .sorted { a, b in
                if a.day != b.day { return a.day < b.day }
                if a.entry.createdAt != b.entry.createdAt { return a.entry.createdAt < b.entry.createdAt }
                return a.offset < b.offset
            }
        entryCount = counted.count

        // Writing time.
        var hours = [Int](repeating: 0, count: 24)
        var written = 0
        var calendars: [String: Calendar?] = [:]
        // "Written in OpenJournal" is `source == nil`: imports always set `source` (spec/FORMAT.md), and the editor
        // never does. An entry with a time zone that is not known has no writing hour.
        for item in counted where item.entry.source == nil {
            let zone = item.entry.timeZone
            let calendar: Calendar?
            if let known = calendars[zone] {
                calendar = known
            } else {
                calendar = TimeZone(identifier: zone).map { timeZone in
                    var calendar = Calendar(identifier: .gregorian)
                    calendar.timeZone = timeZone
                    return calendar
                }
                calendars.updateValue(calendar, forKey: zone)
            }
            guard let calendar else { continue }
            hours[calendar.component(.hour, from: item.entry.createdAt)] += 1
            written += 1
        }
        var usual = Self.hourOrder[0]
        for hour in Self.hourOrder.dropFirst() where hours[hour] > hours[usual] { usual = hour }
        writingHours = hours
        writtenCount = written
        usualHour = written >= Self.minimumWrittenEntries ? usual : nil

        // Words, photos and videos.
        var total = 0
        var longest: LongestEntry?
        var wordsByMonth: [StatsMonth: Int] = [:]
        var photosByMonth: [StatsMonth: Int] = [:]
        var videosByMonth: [StatsMonth: Int] = [:]
        for item in counted {
            let month = StatsMonth(item.day)
            let words = Self.wordCount(item.entry.body)
            total += words
            wordsByMonth[month, default: 0] += words
            // Counted entries are oldest first, so on a tie the newer entry wins.
            if words > 0, words >= longest?.words ?? 0 { longest = LongestEntry(id: item.entry.id, words: words) }
            for ref in item.entry.media {
                switch ref.type {
                case .photo, .livePhoto: photosByMonth[month, default: 0] += 1
                case .video: videosByMonth[month, default: 0] += 1
                }
            }
        }
        var months: [StatsMonth] = []
        if let first = counted.first {
            var month = StatsMonth(first.day)
            while month <= StatsMonth(today) {
                months.append(month)
                month = month.next
            }
        }
        totalWords = total
        averageWords = counted.isEmpty ? 0 : Int((Double(total) / Double(counted.count)).rounded())
        self.longest = longest
        wordsPerMonth = months.map { MonthCount(month: $0, count: wordsByMonth[$0] ?? 0) }
        mediaPerMonth = months.map {
            MonthMedia(month: $0, photos: photosByMonth[$0] ?? 0, videos: videosByMonth[$0] ?? 0)
        }
        photoCount = photosByMonth.values.reduce(0, +)
        videoCount = videosByMonth.values.reduce(0, +)

        topPlaces = Self.topPlaces(of: counted)
        (topMoods, moodMonths) = Self.moods(of: counted)

        onThisDay = counted.reversed().compactMap { item in
            guard item.day.month == today.month, item.day.day == today.day, item.day.year < today.year else {
                return nil
            }
            return PastEntry(id: item.entry.id, day: item.entry.day, yearsAgo: today.year - item.day.year)
        }
    }

    /// The words of `body`: the tokens of its plain text (`EntrySearch.plain`), split at spaces and line breaks, that
    /// hold a letter or a number. Markdown marks and a lone "—" are not words.
    public static func wordCount(_ body: String) -> Int {
        var count = 0
        // The token read so far holds a letter or a number.
        var isWord = false
        for scalar in EntrySearch.plain(body).unicodeScalars {
            if EntrySearch.isSpace(scalar) {
                if isWord { count += 1 }
                isWord = false
            } else if !isWord, isLetterOrNumber(scalar) {
                isWord = true
            }
        }
        return isWord ? count + 1 : count
    }

    /// The mood words of an entry's extras, each once, in order.
    ///
    /// The one parser of moods. The Apple Journal import writes a mood as `Extra(kind: "mood")` with the text
    /// "<states> · <context>" ("Calm, Content · Family"); the words are the states: the text before the first "·"
    /// (with or without spaces around it), split at ",", trimmed. A text with no "·" is all states, so a mood the
    /// import wrote with its context only ("Family") counts its text as a mood word. "· Family" has no word.
    public static func moodWords(_ extras: [Extra]) -> [String] {
        var words: [String] = []
        for extra in extras where extra.kind == "mood" {
            let states = extra.text.firstIndex(of: "·").map { extra.text[..<$0] } ?? extra.text[...]
            for part in states.split(separator: ",") {
                let word = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !word.isEmpty, !words.contains(word) { words.append(word) }
            }
        }
        return words
    }

    // MARK: Private

    private struct Counted {
        let entry: Entry
        let day: CalendarDay
        /// The position in the input: the last tie breaker of the order.
        let offset: Int
    }

    private struct MonthWord: Hashable {
        let month: StatsMonth
        /// The folded word.
        let key: [UInt8]
    }

    /// How many entries of one group have a name (folded).
    private struct NameCount {
        /// The first spelling, trimmed.
        let name: String
        var entries: Int
        /// The index of the last counted entry that had the name.
        var lastEntry: Int
    }

    /// Folded generic names: they name a group only when it has no other name ("Visited place" never does).
    private static let home = Array("home".utf8)
    private static let work = Array("work".utf8)
    private static let visitedPlace = Array("visited place".utf8)

    /// The valid places of the counted entries, in order, in groups of `placeGroupMeters`. A group's name is its most
    /// used name (in the most entries; a tie goes to the folded name A–Z) that is not "Home", "Work" or "Visited
    /// place"; else Home or Work by the same rule. A group with no other name is left out. Names are compared folded
    /// (case and accents ignored, trimmed, as search does) and count once per entry.
    private static func topPlaces(of counted: [Counted]) -> [PlaceGroupStat] {
        var points: [GeoPoint] = []
        var owners: [(entry: Int, name: String)] = []
        for (index, item) in counted.enumerated() {
            for place in JournalMap.validPlaces(of: item.entry) {
                points.append(GeoPoint(latitude: place.latitude, longitude: place.longitude))
                owners.append((index, place.name))
            }
        }

        var folder = Folder()
        var groups: [(stat: PlaceGroupStat, key: [UInt8], order: Int)] = []
        for (order, cluster) in GeoPoint.clusters(points, within: placeGroupMeters).enumerated() {
            var ids: [UUID] = []
            var lastEntry = -1
            var names: [[UInt8]: NameCount] = [:]
            // Members are in input order, so each entry's places come together and entries come oldest first.
            for member in cluster.members {
                let owner = owners[member]
                if owner.entry != lastEntry { ids.append(counted[owner.entry].entry.id) }
                lastEntry = owner.entry
                let name = owner.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                let key = folder.fold(name)
                if var known = names[key] {
                    guard known.lastEntry != owner.entry else { continue }
                    known.entries += 1
                    known.lastEntry = owner.entry
                    names[key] = known
                } else {
                    names[key] = NameCount(name: name, entries: 1, lastEntry: owner.entry)
                }
            }
            let ranked = names.sorted { a, b in
                a.value.entries != b.value.entries
                    ? a.value.entries > b.value.entries : a.key.lexicographicallyPrecedes(b.key)
            }
            let best =
                ranked.first { $0.key != home && $0.key != work && $0.key != visitedPlace }
                ?? ranked.first { $0.key != visitedPlace }
            guard let best else { continue }
            groups.append(
                (PlaceGroupStat(name: best.value.name, center: cluster.anchor, entryIDs: ids), best.key, order))
        }
        groups.sort { a, b in
            if a.stat.entryIDs.count != b.stat.entryIDs.count { return a.stat.entryIDs.count > b.stat.entryIDs.count }
            if a.key != b.key { return a.key.lexicographicallyPrecedes(b.key) }
            return a.order < b.order
        }
        return groups.prefix(topPlaceCount).map(\.stat)
    }

    /// The top mood words and their months. A word counts once per entry (`moodWords`); words are compared folded
    /// (case and accents ignored, as place names), and a word shows as its first spelling in counted order.
    private static func moods(of counted: [Counted]) -> ([WordCount], [MoodMonth]) {
        var folder = Folder()
        var totals: [[UInt8]: Int] = [:]
        var spellings: [[UInt8]: String] = [:]
        var byMonth: [MonthWord: Int] = [:]
        for item in counted {
            let month = StatsMonth(item.day)
            var seen: Set<[UInt8]> = []
            for word in moodWords(item.entry.extras) {
                let key = folder.fold(word)
                guard seen.insert(key).inserted else { continue }
                if spellings[key] == nil { spellings[key] = word }
                totals[key, default: 0] += 1
                byMonth[MonthWord(month: month, key: key), default: 0] += 1
            }
        }
        let top = totals.sorted { a, b in
            a.value != b.value ? a.value > b.value : a.key.lexicographicallyPrecedes(b.key)
        }
        .prefix(topMoodCount)
        let kept = Set(top.map(\.key))
        let months = byMonth.filter { kept.contains($0.key.key) }
            .sorted { a, b in
                a.key.month != b.key.month ? a.key.month < b.key.month : a.key.key.lexicographicallyPrecedes(b.key.key)
            }
            .map { MoodMonth(month: $0.key.month, word: spellings[$0.key.key] ?? "", count: $0.value) }
        return (top.map { WordCount(word: spellings[$0.key] ?? "", count: $0.value) }, months)
    }

    /// A letter or a number (Unicode general categories L and N).
    private static func isLetterOrNumber(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII {
            let value = scalar.value
            return (0x30...0x39).contains(value) || (0x41...0x5A).contains(value) || (0x61...0x7A).contains(value)
        }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber,
            .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }
}
