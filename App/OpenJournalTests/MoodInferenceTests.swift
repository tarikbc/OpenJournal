import Foundation
import FoundationModels
import OpenJournalCore
import Testing
@testable import OpenJournal

/// Mood suggestions from Apple's on-device model: the vocabulary the model picks from, how its answer becomes a
/// suggestion, what the app says when the model cannot run, and the Debug fake that UI tests script. The real model
/// does not run in unit tests; it is checked on the iPhone.
struct MoodInferenceTests {
    @Test func vocabularyMapsBothWays() {
        for label in MoodLabel.allCases {
            #expect(MoodLabel(generated: GeneratedLabel(label)) == label)
        }
        for generated in GeneratedLabel.allCases {
            #expect(GeneratedLabel(MoodLabel(generated: generated)) == generated)
        }
        #expect(Set(MoodLabel.allCases.map { GeneratedLabel($0) }).count == 38)
        #expect(GeneratedLabel.allCases.count == 38)

        for association in MoodAssociation.allCases {
            #expect(MoodAssociation(generated: GeneratedAssociation(association)) == association)
        }
        for generated in GeneratedAssociation.allCases {
            #expect(GeneratedAssociation(MoodAssociation(generated: generated)) == generated)
        }
        #expect(Set(MoodAssociation.allCases.map { GeneratedAssociation($0) }).count == 18)
        #expect(GeneratedAssociation.allCases.count == 18)

        for valence in MoodValence.allCases {
            #expect(MoodValence(generated: GeneratedValence(valence)) == valence)
        }
        for generated in GeneratedValence.allCases {
            #expect(GeneratedValence(MoodValence(generated: generated)) == generated)
        }
        #expect(Set(MoodValence.allCases.map { GeneratedValence($0) }).count == 7)
        #expect(GeneratedValence.allCases.count == 7)

        #expect(MoodConfidence(generated: .high) == .high)
        #expect(MoodConfidence(generated: .medium) == .medium)
        #expect(MoodConfidence(generated: .low) == .low)
    }

    @Test func generatedMoodBecomesSuggestion() {
        let gym = GeneratedMood(
            labels: [.happy, .proud], associations: [.fitness], valence: .pleasant, confidence: .high)
        #expect(
            gym.suggestion
                == MoodSuggestion(
                    checkIn: MoodCheckIn(valence: .pleasant, labels: [.happy, .proud], associations: [.fitness]),
                    confidence: .high))

        // Duplicates are dropped (the first stays), then at most 3 labels and 2 associations are kept, in order.
        let many = GeneratedMood(
            labels: [.drained, .stressed, .drained, .worried, .anxious],
            associations: [.work, .work, .money, .family], valence: .unpleasant, confidence: .medium)
        #expect(
            many.suggestion
                == MoodSuggestion(
                    checkIn: MoodCheckIn(
                        valence: .unpleasant, labels: [.drained, .stressed, .worried], associations: [.work, .money]),
                    confidence: .medium))

        let four = GeneratedMood(
            labels: [.calm, .content, .peaceful, .grateful], associations: [.selfCare, .weather, .currentEvents],
            valence: .slightlyPleasant, confidence: .low)
        #expect(four.suggestion.checkIn.labels == [.calm, .content, .peaceful])
        #expect(four.suggestion.checkIn.associations == [.selfCare, .weather])

        // No label: the mood text is the valence title.
        let bare = GeneratedMood(labels: [], associations: [], valence: .neutral, confidence: .low)
        #expect(bare.suggestion == MoodSuggestion(checkIn: MoodCheckIn(valence: .neutral), confidence: .low))
        #expect(bare.suggestion.checkIn.extra.text == "Neutral")
        #expect(four.suggestion.checkIn.extra.text == "Calm, Content, Peaceful · Self Care, Weather")
    }

    @Test func availabilityMessages() {
        #expect(MoodInferenceAvailability.available.message == nil)
        #expect(
            MoodInferenceAvailability.notEnabled.message
                == "Turn on Apple Intelligence in Settings › Apple Intelligence & Siri to suggest moods.")
        #expect(
            MoodInferenceAvailability.notEligible.message
                == "This iPhone cannot run Apple Intelligence, so OpenJournal cannot suggest moods.")
        #expect(
            MoodInferenceAvailability.notReady.message == "Apple Intelligence is getting ready. Try again later.")

        // The system model's availability, mapped.
        #expect(FoundationModelsMoodInferrer.availability(.available) == .available)
        #expect(FoundationModelsMoodInferrer.availability(.unavailable(.appleIntelligenceNotEnabled)) == .notEnabled)
        #expect(FoundationModelsMoodInferrer.availability(.unavailable(.deviceNotEligible)) == .notEligible)
        #expect(FoundationModelsMoodInferrer.availability(.unavailable(.modelNotReady)) == .notReady)
    }

    @Test func fakeAnswers() async throws {
        // Without the launch arguments the app uses the real model.
        #expect(FakeMoodInferrer.from(arguments: ["app", "-uitest-memory"]) == nil)

        let fake = try #require(FakeMoodInferrer.from(arguments: ["app", "-uitest-memory", "-uitest-mood-ai"]))
        #expect(fake.availability() == .available)
        #expect(
            try await fake.suggest(for: "Went to the Gym before work")
                == MoodSuggestion(
                    checkIn: MoodCheckIn(valence: .pleasant, labels: [.happy], associations: [.fitness]),
                    confidence: .high))
        #expect(
            try await fake.suggest(for: "So tired after the meeting")
                == MoodSuggestion(
                    checkIn: MoodCheckIn(valence: .slightlyUnpleasant, labels: [.drained], associations: [.work]),
                    confidence: .medium))
        #expect(
            try await fake.suggest(for: "A walk by the river")
                == MoodSuggestion(checkIn: MoodCheckIn(valence: .neutral, labels: [.calm]), confidence: .low))

        // "-uitest-mood-ai-off": Apple Intelligence is off, and nothing is suggested.
        let off = try #require(FakeMoodInferrer.from(arguments: ["app", "-uitest-mood-ai-off"]))
        #expect(off.availability() == .notEnabled)
        await #expect(throws: (any Error).self) { try await off.suggest(for: "Went to the gym") }

        // "-uitest-mood-ai-slow": each answer after a second, or after the seconds that follow it.
        #expect(FakeMoodInferrer.from(arguments: ["app", "-uitest-mood-ai-slow"])?.delay == .seconds(1))
        #expect(FakeMoodInferrer.from(arguments: ["app", "-uitest-mood-ai-slow", "-uitest-memory"])?.delay == .seconds(1))
        #expect(FakeMoodInferrer.from(arguments: ["app", "-uitest-mood-ai-slow", "3"])?.delay == .seconds(3))
    }
}
