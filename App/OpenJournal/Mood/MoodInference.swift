import Foundation
import FoundationModels
import OpenJournalCore

/// Whether moods can be suggested on this iPhone, and what to tell the user when not.
enum MoodInferenceAvailability: Equatable, Sendable {
    case available
    /// Apple Intelligence is off.
    case notEnabled
    /// The iPhone cannot run Apple Intelligence.
    case notEligible
    /// The model is still downloading or getting ready.
    case notReady

    /// How to make suggestions possible; nil when they are.
    var message: String? {
        switch self {
        case .available: nil
        case .notEnabled: "Turn on Apple Intelligence in Settings › Apple Intelligence & Siri to suggest moods."
        case .notEligible: "This iPhone cannot run Apple Intelligence, so OpenJournal cannot suggest moods."
        case .notReady: "Apple Intelligence is getting ready. Try again later."
        }
    }
}

/// Suggests a mood for one entry's text (`MoodSuggestionText`). Callers ask `availability()` first; `suggest` throws
/// the model's errors unchanged (guardrail, unsupported language, context window, …), and the caller skips the entry.
protocol MoodInferring: Sendable {
    func availability() -> MoodInferenceAvailability
    func suggest(for text: String) async throws -> MoodSuggestion
}

/// Apple's on-device model (`SystemLanguageModel.default`): the text never leaves the iPhone. Each call is a new
/// session with the same fixed instructions and greedy sampling, so entries do not see each other and the same text
/// gets the same answer. Nothing here prints or logs the text, the answer or an error.
struct FoundationModelsMoodInferrer: MoodInferring {
    /// Fixed, in English, and with no user data: the entry's text goes only in the prompt.
    static let instructions = """
        You read one private journal entry. It can be in any language. \
        Pick the writer's overall mood for that day, using only the given words. \
        Then say how sure you are of the mood.
        """

    func availability() -> MoodInferenceAvailability {
        Self.availability(SystemLanguageModel.default.availability)
    }

    func suggest(for text: String) async throws -> MoodSuggestion {
        let session = LanguageModelSession(instructions: Self.instructions)
        let response = try await session.respond(
            to: text, generating: GeneratedMood.self, options: GenerationOptions(samplingMode: .greedy))
        return response.content.suggestion
    }

    /// A reason this app does not know (a newer one) reads as "getting ready": it promises nothing about the iPhone or
    /// the user's settings.
    static func availability(_ availability: SystemLanguageModel.Availability) -> MoodInferenceAvailability {
        switch availability {
        case .available: .available
        case .unavailable(.appleIntelligenceNotEnabled): .notEnabled
        case .unavailable(.deviceNotEligible): .notEligible
        case .unavailable(.modelNotReady): .notReady
        case .unavailable: .notReady
        }
    }
}

// MARK: - What the model generates

/// The model's answer: Apple's mood words only (the same as the mood sheet's), so it can be saved as a check-in.
@Generable(description: "The writer's overall mood for the day of one journal entry")
struct GeneratedMood {
    @Guide(description: "One to three words for how the writer felt that day, the strongest first", .count(1...3))
    var labels: [GeneratedLabel]

    @Guide(description: "Up to two areas of life the mood relates to, the most important first", .maximumCount(2))
    var associations: [GeneratedAssociation]

    @Guide(description: "How pleasant the writer's day felt overall")
    var valence: GeneratedValence

    @Guide(description: "How sure you are of this mood from the text")
    var confidence: GeneratedConfidence

    /// Duplicates dropped (the first stays), then at most 3 labels and 2 associations, in the model's order. With no
    /// label the mood text is the valence title (`MoodCheckIn.labelText`).
    var suggestion: MoodSuggestion {
        MoodSuggestion(
            checkIn: MoodCheckIn(
                valence: MoodValence(generated: valence),
                labels: Array(Self.unique(labels.map { MoodLabel(generated: $0) }).prefix(3)),
                associations: Array(Self.unique(associations.map { MoodAssociation(generated: $0) }).prefix(2))),
            confidence: MoodConfidence(generated: confidence))
    }

    private static func unique<T: Equatable>(_ items: [T]) -> [T] {
        items.reduce(into: []) { kept, item in
            if !kept.contains(item) { kept.append(item) }
        }
    }
}

/// Apple's 38 `MoodLabel`s, as the model writes them.
@Generable
enum GeneratedLabel: CaseIterable {
    case amazed, amused, angry, annoyed, anxious, ashamed, brave, calm, confident, content, disappointed, discouraged
    case disgusted, drained, embarrassed, excited, frustrated, grateful, guilty, happy, hopeful, hopeless, indifferent
    case irritated, jealous, joyful, lonely, overwhelmed, passionate, peaceful, proud, relieved, sad, satisfied, scared
    case stressed, surprised, worried
}

/// Apple's 18 `MoodAssociation`s, as the model writes them.
@Generable
enum GeneratedAssociation: CaseIterable {
    case community, currentEvents, dating, education, family, fitness, friends, health, hobbies, identity, money
    case partner, selfCare, spirituality, tasks, travel, weather, work
}

/// The 7 `MoodValence` steps, as the model writes them.
@Generable
enum GeneratedValence: CaseIterable {
    case veryUnpleasant, unpleasant, slightlyUnpleasant, neutral, slightlyPleasant, pleasant, veryPleasant
}

@Generable
enum GeneratedConfidence: CaseIterable {
    case high, medium, low
}

// MARK: - The model's words and the app's: one switch each way

extension MoodLabel {
    init(generated label: GeneratedLabel) {
        self =
            switch label {
            case .amazed: .amazed
            case .amused: .amused
            case .angry: .angry
            case .annoyed: .annoyed
            case .anxious: .anxious
            case .ashamed: .ashamed
            case .brave: .brave
            case .calm: .calm
            case .confident: .confident
            case .content: .content
            case .disappointed: .disappointed
            case .discouraged: .discouraged
            case .disgusted: .disgusted
            case .drained: .drained
            case .embarrassed: .embarrassed
            case .excited: .excited
            case .frustrated: .frustrated
            case .grateful: .grateful
            case .guilty: .guilty
            case .happy: .happy
            case .hopeful: .hopeful
            case .hopeless: .hopeless
            case .indifferent: .indifferent
            case .irritated: .irritated
            case .jealous: .jealous
            case .joyful: .joyful
            case .lonely: .lonely
            case .overwhelmed: .overwhelmed
            case .passionate: .passionate
            case .peaceful: .peaceful
            case .proud: .proud
            case .relieved: .relieved
            case .sad: .sad
            case .satisfied: .satisfied
            case .scared: .scared
            case .stressed: .stressed
            case .surprised: .surprised
            case .worried: .worried
            }
    }
}

extension GeneratedLabel {
    init(_ label: MoodLabel) {
        self =
            switch label {
            case .amazed: .amazed
            case .amused: .amused
            case .angry: .angry
            case .annoyed: .annoyed
            case .anxious: .anxious
            case .ashamed: .ashamed
            case .brave: .brave
            case .calm: .calm
            case .confident: .confident
            case .content: .content
            case .disappointed: .disappointed
            case .discouraged: .discouraged
            case .disgusted: .disgusted
            case .drained: .drained
            case .embarrassed: .embarrassed
            case .excited: .excited
            case .frustrated: .frustrated
            case .grateful: .grateful
            case .guilty: .guilty
            case .happy: .happy
            case .hopeful: .hopeful
            case .hopeless: .hopeless
            case .indifferent: .indifferent
            case .irritated: .irritated
            case .jealous: .jealous
            case .joyful: .joyful
            case .lonely: .lonely
            case .overwhelmed: .overwhelmed
            case .passionate: .passionate
            case .peaceful: .peaceful
            case .proud: .proud
            case .relieved: .relieved
            case .sad: .sad
            case .satisfied: .satisfied
            case .scared: .scared
            case .stressed: .stressed
            case .surprised: .surprised
            case .worried: .worried
            }
    }
}

extension MoodAssociation {
    init(generated association: GeneratedAssociation) {
        self =
            switch association {
            case .community: .community
            case .currentEvents: .currentEvents
            case .dating: .dating
            case .education: .education
            case .family: .family
            case .fitness: .fitness
            case .friends: .friends
            case .health: .health
            case .hobbies: .hobbies
            case .identity: .identity
            case .money: .money
            case .partner: .partner
            case .selfCare: .selfCare
            case .spirituality: .spirituality
            case .tasks: .tasks
            case .travel: .travel
            case .weather: .weather
            case .work: .work
            }
    }
}

extension GeneratedAssociation {
    init(_ association: MoodAssociation) {
        self =
            switch association {
            case .community: .community
            case .currentEvents: .currentEvents
            case .dating: .dating
            case .education: .education
            case .family: .family
            case .fitness: .fitness
            case .friends: .friends
            case .health: .health
            case .hobbies: .hobbies
            case .identity: .identity
            case .money: .money
            case .partner: .partner
            case .selfCare: .selfCare
            case .spirituality: .spirituality
            case .tasks: .tasks
            case .travel: .travel
            case .weather: .weather
            case .work: .work
            }
    }
}

extension MoodValence {
    init(generated valence: GeneratedValence) {
        self =
            switch valence {
            case .veryUnpleasant: .veryUnpleasant
            case .unpleasant: .unpleasant
            case .slightlyUnpleasant: .slightlyUnpleasant
            case .neutral: .neutral
            case .slightlyPleasant: .slightlyPleasant
            case .pleasant: .pleasant
            case .veryPleasant: .veryPleasant
            }
    }
}

extension GeneratedValence {
    init(_ valence: MoodValence) {
        self =
            switch valence {
            case .veryUnpleasant: .veryUnpleasant
            case .unpleasant: .unpleasant
            case .slightlyUnpleasant: .slightlyUnpleasant
            case .neutral: .neutral
            case .slightlyPleasant: .slightlyPleasant
            case .pleasant: .pleasant
            case .veryPleasant: .veryPleasant
            }
    }
}

extension MoodConfidence {
    init(generated confidence: GeneratedConfidence) {
        self =
            switch confidence {
            case .high: .high
            case .medium: .medium
            case .low: .low
            }
    }
}
