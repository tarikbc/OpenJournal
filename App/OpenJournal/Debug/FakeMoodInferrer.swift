#if DEBUG
import Foundation
import OpenJournalCore

/// Mood suggestions for UI tests: no model, fixed answers by a keyword in the text (any case). "gym": Happy · Fitness,
/// Pleasant, high. "tired": Drained · Work, Slightly Unpleasant, medium. Anything else: Calm, Neutral, low.
///
/// The launch argument "-uitest-mood-ai" selects it; "-uitest-mood-ai-off" selects it with Apple Intelligence off
/// (`.notEnabled`), and then it suggests nothing.
struct FakeMoodInferrer: MoodInferring {
    static let launchArgument = "-uitest-mood-ai"
    static let offArgument = "-uitest-mood-ai-off"

    /// What `suggest` throws while Apple Intelligence is off, as the real model would.
    struct Unavailable: Error {}

    let state: MoodInferenceAvailability

    /// The fake for the launch arguments; nil without them (the real model).
    static func from(arguments: [String]) -> FakeMoodInferrer? {
        if arguments.contains(offArgument) { return FakeMoodInferrer(state: .notEnabled) }
        if arguments.contains(launchArgument) { return FakeMoodInferrer(state: .available) }
        return nil
    }

    func availability() -> MoodInferenceAvailability {
        state
    }

    func suggest(for text: String) async throws -> MoodSuggestion {
        guard state == .available else { throw Unavailable() }
        if text.localizedCaseInsensitiveContains("gym") {
            return MoodSuggestion(
                checkIn: MoodCheckIn(valence: .pleasant, labels: [.happy], associations: [.fitness]), confidence: .high)
        }
        if text.localizedCaseInsensitiveContains("tired") {
            return MoodSuggestion(
                checkIn: MoodCheckIn(valence: .slightlyUnpleasant, labels: [.drained], associations: [.work]),
                confidence: .medium)
        }
        return MoodSuggestion(checkIn: MoodCheckIn(valence: .neutral, labels: [.calm]), confidence: .low)
    }
}
#endif
