#if DEBUG
import Foundation
import OpenJournalCore

/// Mood suggestions for UI tests: no model, fixed answers by a keyword in the text (any case). "gym": Happy · Fitness,
/// Pleasant, high. "tired": Drained · Work, Slightly Unpleasant, low. "pizza": Calm, Neutral, medium (saved at once). Anything else: Calm, Neutral, low.
///
/// The launch argument "-uitest-mood-ai" selects it; "-uitest-mood-ai-off" selects it with Apple Intelligence off
/// (`.notEnabled`), and then it suggests nothing; "-uitest-mood-ai-slow" selects it with each answer after a second
/// (to see a "Suggest moods" run in progress), or after the number of seconds that follows it ("-uitest-mood-ai-slow 3",
/// to see the mood sheet's "Suggesting a mood…").
struct FakeMoodInferrer: MoodInferring {
    static let launchArgument = "-uitest-mood-ai"
    static let offArgument = "-uitest-mood-ai-off"
    static let slowArgument = "-uitest-mood-ai-slow"

    /// What `suggest` throws while Apple Intelligence is off, as the real model would.
    struct Unavailable: Error {}

    let state: MoodInferenceAvailability
    /// The wait before each answer (Stop ends it).
    var delay: Duration = .zero

    /// The fake for the launch arguments; nil without them (the real model).
    static func from(arguments: [String]) -> FakeMoodInferrer? {
        if arguments.contains(offArgument) { return FakeMoodInferrer(state: .notEnabled) }
        if let index = arguments.firstIndex(of: slowArgument) {
            let seconds = arguments.indices.contains(index + 1) ? Double(arguments[index + 1]) : nil
            return FakeMoodInferrer(state: .available, delay: .seconds(seconds ?? 1))
        }
        if arguments.contains(launchArgument) { return FakeMoodInferrer(state: .available) }
        return nil
    }

    func availability() -> MoodInferenceAvailability {
        state
    }

    func suggest(for text: String) async throws -> MoodSuggestion {
        guard state == .available else { throw Unavailable() }
        if delay > .zero { try await Task.sleep(for: delay) }
        if text.localizedCaseInsensitiveContains("gym") {
            return MoodSuggestion(
                checkIn: MoodCheckIn(valence: .pleasant, labels: [.happy], associations: [.fitness]), confidence: .high)
        }
        if text.localizedCaseInsensitiveContains("tired") {
            return MoodSuggestion(
                checkIn: MoodCheckIn(valence: .slightlyUnpleasant, labels: [.drained], associations: [.work]),
                confidence: .low)
        }
        if text.localizedCaseInsensitiveContains("pizza") {
            return MoodSuggestion(checkIn: MoodCheckIn(valence: .neutral, labels: [.calm]), confidence: .medium)
        }
        return MoodSuggestion(checkIn: MoodCheckIn(valence: .neutral, labels: [.calm]), confidence: .low)
    }
}
#endif
