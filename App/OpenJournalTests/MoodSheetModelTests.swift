import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The mood sheet: a new check-in starts at Neutral with nothing picked, an entry's mood opens with its words picked,
/// words that are not Apple's are kept, and Save is on only after a change.
@MainActor
struct MoodSheetModelTests {
    @Test func newCheckInStartsNeutral() {
        let model = MoodSheetModel(current: nil)
        #expect(model.valence == .neutral)
        #expect(model.labels.isEmpty)
        #expect(model.associations.isEmpty)
        #expect(model.otherLabels.isEmpty && model.otherAssociations.isEmpty)
        #expect(!model.hasChanges)
        #expect(!model.hasMood)
        #expect(model.orderedLabels == MoodLabel.ordered(for: .neutral))
        #expect(model.result.extra.text == "Neutral")

        // The slider alone is a check-in: its title is the label part.
        model.valence = .slightlyPleasant
        #expect(model.hasChanges)
        #expect(model.result.extra == Extra(kind: "mood", text: "Slightly Pleasant"))
        #expect(model.orderedLabels == MoodLabel.ordered(for: .slightlyPleasant))
        model.valence = .neutral
        #expect(!model.hasChanges)
    }

    @Test func editsExistingMood() {
        let model = MoodSheetModel(current: MoodCheckIn.parse("Calm · Work"))
        #expect(model.hasMood)
        #expect(model.valence == .pleasant)
        #expect(model.labels == [.calm])
        #expect(model.associations == [.work])
        #expect(!model.hasChanges)

        model.toggle(.happy)
        #expect(model.labels == [.calm, .happy])
        #expect(model.result.extra.text == "Calm, Happy · Work")
        #expect(model.hasChanges)

        // A second tap takes a word out again; the same words in the same order are no change.
        model.toggle(.happy)
        #expect(model.labels == [.calm])
        #expect(!model.hasChanges)
        model.toggle(MoodAssociation.work)
        #expect(model.associations.isEmpty)
        #expect(model.result.extra.text == "Calm")
        #expect(model.hasChanges)
        model.toggle(MoodAssociation.friends)
        #expect(model.result.extra.text == "Calm · Friends")
    }

    /// Words that are not Apple's (an import's) are kept as text: Save keeps them after the words picked.
    @Test func keepsOtherWords() {
        let model = MoodSheetModel(current: MoodCheckIn.parse("Calm, Gratidão · Family, Viagem"))
        #expect(model.labels == [.calm])
        #expect(model.otherLabels == ["Gratidão"])
        #expect(model.associations == [.family])
        #expect(model.otherAssociations == ["Viagem"])
        #expect(!model.hasChanges)

        model.toggle(.happy)
        #expect(model.result.extra.text == "Calm, Happy, Gratidão · Family, Viagem")
        #expect(model.result.otherLabels == ["Gratidão"])
        #expect(model.result.otherAssociations == ["Viagem"])
    }
}
