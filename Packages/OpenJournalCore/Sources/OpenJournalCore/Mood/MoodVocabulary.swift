import Foundation

/// How pleasant a mood is: Apple's seven `HKStateOfMind.Valence` classifications.
public enum MoodValence: Int, CaseIterable, Sendable {
    case veryUnpleasant = 1, unpleasant, slightlyUnpleasant, neutral, slightlyPleasant, pleasant, veryPleasant

    public var title: String {
        switch self {
        case .veryUnpleasant: "Very Unpleasant"
        case .unpleasant: "Unpleasant"
        case .slightlyUnpleasant: "Slightly Unpleasant"
        case .neutral: "Neutral"
        case .slightlyPleasant: "Slightly Pleasant"
        case .pleasant: "Pleasant"
        case .veryPleasant: "Very Pleasant"
        }
    }

    /// The center of the step's bin, from -1 to 1: (step - 4) x 2/7.
    public var value: Double { Double(rawValue - 4) * 2 / 7 }

    /// The step whose bin (width 2/7, from -1) holds `value`; values out of range give the first or last step. A value
    /// that is not finite (NaN, infinity) is Neutral.
    public init(value: Double) {
        guard value.isFinite else {
            self = .neutral
            return
        }
        let clamped = min(1, max(-1, value))
        let index = Int(((clamped + 1) / (2.0 / 7.0)).rounded(.down))
        self = MoodValence(rawValue: min(7, max(1, index + 1))) ?? .neutral
    }
}

public enum MoodSide: Sendable {
    case pleasant, unpleasant, neutral
}

/// Apple's 38 `HKStateOfMind.Label` words (the Health app's English titles).
public enum MoodLabel: String, CaseIterable, Sendable {
    case amazed, amused, angry, annoyed, anxious, ashamed, brave, calm, confident, content, disappointed, discouraged
    case disgusted, drained, embarrassed, excited, frustrated, grateful, guilty, happy, hopeful, hopeless, indifferent
    case irritated, jealous, joyful, lonely, overwhelmed, passionate, peaceful, proud, relieved, sad, satisfied, scared
    case stressed, surprised, worried

    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }

    public var side: MoodSide {
        switch self {
        case .amazed, .amused, .brave, .calm, .confident, .content, .excited, .grateful, .happy, .hopeful, .joyful,
            .passionate, .peaceful, .proud, .relieved, .satisfied, .surprised:
            .pleasant
        case .indifferent:
            .neutral
        default:
            .unpleasant
        }
    }

    /// All labels, the ones of the valence's side first, each group A-Z. Neutral starts with Indifferent, Calm,
    /// Content and Peaceful.
    public static func ordered(for valence: MoodValence) -> [MoodLabel] {
        switch valence {
        case .veryPleasant, .pleasant, .slightlyPleasant:
            return allCases.filter { $0.side == .pleasant } + allCases.filter { $0.side != .pleasant }
        case .veryUnpleasant, .unpleasant, .slightlyUnpleasant:
            return allCases.filter { $0.side == .unpleasant } + allCases.filter { $0.side != .unpleasant }
        case .neutral:
            let first: [MoodLabel] = [.indifferent, .calm, .content, .peaceful]
            return first + allCases.filter { !first.contains($0) }
        }
    }
}

/// Apple's 18 `HKStateOfMind.Association` words.
public enum MoodAssociation: String, CaseIterable, Sendable {
    case community, currentEvents, dating, education, family, fitness, friends, health, hobbies, identity, money
    case partner, selfCare, spirituality, tasks, travel, weather, work

    public var title: String {
        switch self {
        case .currentEvents: "Current Events"
        case .selfCare: "Self Care"
        default: rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }
}
