import Foundation

/// One mood check-in: how pleasant, the words picked (in the order picked) and what they relate to. Words that are
/// not Apple's (an imported "Gratidão") are kept as text in `otherLabels` and `otherAssociations`.
public struct MoodCheckIn: Sendable, Equatable {
    public var valence: MoodValence
    public var labels: [MoodLabel]
    public var associations: [MoodAssociation]
    public var otherLabels: [String]
    public var otherAssociations: [String]

    public init(
        valence: MoodValence, labels: [MoodLabel] = [], associations: [MoodAssociation] = [],
        otherLabels: [String] = [], otherAssociations: [String] = []
    ) {
        self.valence = valence
        self.labels = labels
        self.associations = associations
        self.otherLabels = otherLabels
        self.otherAssociations = otherAssociations
    }

    /// The label part of the mood text: the labels joined by ", ", or the valence title when there is none.
    public var labelText: String {
        let words = labels.map(\.title) + otherLabels
        return words.isEmpty ? valence.title : words.joined(separator: ", ")
    }

    /// The `mood` extra: "<labels> · <associations>". With no label the label part is the valence title; the
    /// association part is left out when empty. `ContentStats.moodWords` reads this text.
    public var extra: Extra {
        var text = labelText
        let context = associations.map(\.title) + otherAssociations
        if !context.isEmpty { text += " · " + context.joined(separator: ", ") }
        return Extra(kind: "mood", text: text)
    }

    /// Reads a mood text: split at the first "·", then at ",", trimmed and matched to Apple's titles without case.
    /// Other words are kept. A label part that is exactly a valence title sets the valence; else the valence is the
    /// side of the labels (all pleasant, all unpleasant, or neutral).
    public static func parse(_ text: String) -> MoodCheckIn {
        let statesPart: Substring
        let contextPart: Substring
        if let dot = text.firstIndex(of: "·") {
            statesPart = text[..<dot]
            contextPart = text[text.index(after: dot)...]
        } else {
            statesPart = text[...]
            contextPart = ""
        }
        let states = words(statesPart)
        let context = words(contextPart)

        var check = MoodCheckIn(valence: .neutral)
        if states.count == 1, let valence = MoodValence.allCases.first(where: { equal($0.title, states[0]) }) {
            check.valence = valence
        } else {
            for word in states {
                if let label = MoodLabel.allCases.first(where: { equal($0.title, word) }) {
                    if !check.labels.contains(label) { check.labels.append(label) }
                } else if !check.otherLabels.contains(word) {
                    check.otherLabels.append(word)
                }
            }
            let sides = Set(check.labels.map(\.side))
            if sides == [.pleasant] {
                check.valence = .pleasant
            } else if sides == [.unpleasant] {
                check.valence = .unpleasant
            }
        }
        for word in context {
            if let association = MoodAssociation.allCases.first(where: { equal($0.title, word) }) {
                if !check.associations.contains(association) { check.associations.append(association) }
            } else if !check.otherAssociations.contains(word) {
                check.otherAssociations.append(word)
            }
        }
        return check
    }

    private static func words(_ part: Substring) -> [String] {
        part.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func equal(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: .caseInsensitive) == .orderedSame
    }
}
