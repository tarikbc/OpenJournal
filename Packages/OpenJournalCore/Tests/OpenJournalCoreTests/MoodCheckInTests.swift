import Foundation
import Testing

@testable import OpenJournalCore

/// Apple's State of Mind words and the mood text of a check-in ("<labels> · <associations>").
struct MoodCheckInTests {
    /// A tiny seeded generator, so the random test is the same on every run.
    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    @Test func vocabularyMatchesApple() {
        #expect(MoodLabel.allCases.count == 38)
        #expect(MoodAssociation.allCases.count == 18)
        #expect(MoodValence.allCases.count == 7)
        #expect(MoodAssociation.selfCare.title == "Self Care")
        #expect(MoodAssociation.currentEvents.title == "Current Events")
        #expect(MoodLabel.amazed.title == "Amazed")
        #expect(MoodValence.veryUnpleasant.title == "Very Unpleasant")
    }

    @Test func valenceSteps() {
        #expect(abs(MoodValence.slightlyPleasant.value - 0.2857) < 0.001)
        #expect(MoodValence.neutral.value == 0)
        #expect(MoodValence(value: -1) == .veryUnpleasant)
        #expect(MoodValence(value: 0.1) == .neutral)
        #expect(MoodValence(value: 0.9) == .veryPleasant)
        #expect(MoodValence(value: 5) == .veryPleasant)
        #expect(MoodValence(value: -5) == .veryUnpleasant)
        for step in MoodValence.allCases { #expect(MoodValence(value: step.value) == step) }
    }

    /// A value that is not a number (from Health or a bad slider value) never traps: it is Neutral. A huge value is
    /// the first or last step.
    @Test func valenceOfNonFiniteValueIsNeutral() {
        #expect(MoodValence(value: .nan) == .neutral)
        #expect(MoodValence(value: .infinity) == .neutral)
        #expect(MoodValence(value: -.infinity) == .neutral)
        #expect(MoodValence(value: .signalingNaN) == .neutral)
        #expect(MoodValence(value: 1e300) == .veryPleasant)
        #expect(MoodValence(value: -1e300) == .veryUnpleasant)
        #expect(MoodValence(value: .greatestFiniteMagnitude) == .veryPleasant)
        #expect(MoodValence(value: 1) == .veryPleasant)
    }

    @Test func extraText() {
        let both = MoodCheckIn(valence: .pleasant, labels: [.calm, .happy], associations: [.work, .family])
        #expect(both.extra == Extra(kind: "mood", text: "Calm, Happy · Work, Family"))
        let none = MoodCheckIn(valence: .slightlyPleasant, labels: [], associations: [])
        #expect(none.extra.text == "Slightly Pleasant")
        let one = MoodCheckIn(valence: .unpleasant, labels: [.stressed], associations: [])
        #expect(one.extra.text == "Stressed")
        let valenceAndContext = MoodCheckIn(valence: .neutral, labels: [], associations: [.selfCare])
        #expect(valenceAndContext.extra.text == "Neutral · Self Care")
    }

    @Test func parsesImportedText() {
        let imported = MoodCheckIn.parse("Calm, Content · Family")
        #expect(imported.labels == [.calm, .content])
        #expect(imported.associations == [.family])
        #expect(imported.valence == .pleasant)
        #expect(MoodCheckIn.parse("Calm,Content·Family") == imported)
        #expect(MoodCheckIn.parse("calm, CONTENT · family") == imported)
        #expect(MoodCheckIn.parse("Stressed, Calm").valence == .neutral)
        #expect(MoodCheckIn.parse("Sad, Worried").valence == .unpleasant)
        let valenceOnly = MoodCheckIn.parse("Slightly Pleasant · Work")
        #expect(valenceOnly.valence == .slightlyPleasant)
        #expect(valenceOnly.labels.isEmpty)
        #expect(valenceOnly.associations == [.work])
    }

    @Test func unknownWordsAreKept() {
        let parsed = MoodCheckIn.parse("Gratidão, Calm · Família")
        #expect(parsed.labels == [.calm])
        #expect(parsed.otherLabels == ["Gratidão"])
        #expect(parsed.associations.isEmpty)
        #expect(parsed.otherAssociations == ["Família"])
        #expect(parsed.extra.text == "Calm, Gratidão · Família")
    }

    @Test func roundTrip() {
        var generator = SplitMix64(state: 42)
        for _ in 0..<50 {
            let labels = Array(MoodLabel.allCases.shuffled(using: &generator).prefix(Int.random(in: 1...5, using: &generator)))
            let associations = Array(
                MoodAssociation.allCases.shuffled(using: &generator).prefix(Int.random(in: 0...4, using: &generator)))
            let valence = MoodValence.allCases.randomElement(using: &generator)!
            let original = MoodCheckIn(valence: valence, labels: labels, associations: associations)
            let parsed = MoodCheckIn.parse(original.extra.text)
            #expect(parsed.labels == labels)
            #expect(parsed.associations == associations)
            #expect(ContentStats.moodWords([original.extra]) == labels.map(\.title))
        }
    }

    @Test func orderedLabels() {
        let pleasant = MoodLabel.ordered(for: .pleasant)
        #expect(pleasant.first == .amazed)
        #expect(pleasant.prefix(17).allSatisfy { $0.side == .pleasant })
        #expect(MoodLabel.ordered(for: .neutral).first == .indifferent)
        #expect(Array(MoodLabel.ordered(for: .neutral).prefix(4)) == [.indifferent, .calm, .content, .peaceful])
        #expect(MoodLabel.ordered(for: .veryUnpleasant).prefix(20).allSatisfy { $0.side == .unpleasant })
        for valence in MoodValence.allCases {
            let list = MoodLabel.ordered(for: valence)
            #expect(list.count == 38)
            #expect(Set(list).count == 38)
        }
    }
}
