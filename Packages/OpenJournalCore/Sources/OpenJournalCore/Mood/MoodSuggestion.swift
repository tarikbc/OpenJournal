import Foundation

public enum MoodConfidence: String, Sendable, Equatable {
    case high, medium, low
}

/// A mood proposed for an entry from its text, with how sure the proposer is.
public struct MoodSuggestion: Sendable, Equatable {
    public var checkIn: MoodCheckIn
    public var confidence: MoodConfidence

    public init(checkIn: MoodCheckIn, confidence: MoodConfidence) {
        self.checkIn = checkIn
        self.confidence = confidence
    }
}

/// The text a model reads to suggest a mood for an entry.
public enum MoodSuggestionText {
    public static let maxCharacters = 6000
    public static let minimumLetters = 40

    /// The title (unless `hasDefaultTitle` says it is the day's default) and the body's plain text, joined by a blank
    /// line, cut to `maxCharacters` at a word boundary. nil when fewer than `minimumLetters` letters remain.
    public static func text(of entry: Entry, hasDefaultTitle: (Entry) -> Bool) -> String? {
        var parts: [String] = []
        if !hasDefaultTitle(entry), let title = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines),
            !title.isEmpty
        {
            parts.append(title)
        }
        let body = EntrySearch.plain(entry.body).trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { parts.append(body) }
        let text = cut(parts.joined(separator: "\n\n"), to: maxCharacters)
        guard text.reduce(0, { $0 + ($1.isLetter ? 1 : 0) }) >= minimumLetters else { return nil }
        return text
    }

    /// The live suggestion's context line for the day's stress level: "Context: stress level Elevated.".
    public static func stressContext(_ level: StressLevel) -> String {
        "Context: stress level \(level.title)."
    }

    /// `text` with `stressContext(level)` after it, after a blank line; `text` as it is without a level. Only the live
    /// suggestion (the mood sheet and the Done line) adds it, when the open editor's "Your day" card has a level for
    /// the entry's day; "Suggest moods" never does (it reads no Health for past entries).
    public static func withStressContext(_ text: String, level: StressLevel?) -> String {
        guard let level else { return text }
        return text + "\n\n" + stressContext(level)
    }

    /// `text` cut to at most `limit` characters at a word boundary (a hard cut when the first word is longer), with no
    /// space at its ends. A text within the limit stays as it is.
    public static func cut(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let start = text.prefix(limit)
        let cut: Substring
        if text[start.endIndex].isWhitespace {
            cut = start
        } else if let space = start.lastIndex(where: { $0.isWhitespace }) {
            cut = start[..<space]
        } else {
            cut = start
        }
        return cut.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Rules for suggesting moods for old entries in one run.
public enum MoodBackfill {
    /// Entries without a `mood` extra that are not conflict copies and have text worth reading; newest day first,
    /// then in input order.
    public static func candidates(_ entries: [Entry], hasDefaultTitle: (Entry) -> Bool) -> [Entry] {
        let kept = entries.filter { entry in
            entry.conflictOf == nil && !entry.extras.contains(where: { $0.kind == "mood" })
                && MoodSuggestionText.text(of: entry, hasDefaultTitle: hasDefaultTitle) != nil
        }
        return kept.enumerated().sorted { a, b in
            a.element.day != b.element.day ? a.element.day > b.element.day : a.offset < b.offset
        }.map(\.element)
    }

    /// Only low confidence goes to the review list; high and medium are saved at once.
    public static func needsReview(_ suggestion: MoodSuggestion) -> Bool {
        suggestion.confidence == .low
    }

    /// The entry with the suggestion's `mood` extra appended and nothing else changed; nil when the entry already has
    /// a `mood` extra.
    public static func applying(_ suggestion: MoodSuggestion, to entry: Entry) -> Entry? {
        guard !entry.extras.contains(where: { $0.kind == "mood" }) else { return nil }
        var result = entry
        result.extras.append(suggestion.checkIn.extra)
        return result
    }
}
