import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The mood sheet: a new check-in starts at Neutral with nothing picked and can be saved as it is, an entry's mood
/// opens with its words picked, words that are not Apple's are kept, and for an entry's mood Save is on only after a
/// change.
@MainActor
struct MoodSheetModelTests {
    @Test func newCheckInStartsNeutral() {
        let model = MoodSheetModel(current: nil)
        #expect(model.valence == .neutral)
        #expect(model.labels.isEmpty)
        #expect(model.associations.isEmpty)
        #expect(model.otherLabels.isEmpty && model.otherAssociations.isEmpty)
        #expect(!model.hasMood)
        #expect(model.orderedLabels == MoodLabel.ordered(for: .neutral))
        #expect(model.result.extra.text == "Neutral")

        // The slider alone is a check-in: its title is the label part.
        model.valence = .slightlyPleasant
        #expect(model.result.extra == Extra(kind: "mood", text: "Slightly Pleasant"))
        #expect(model.orderedLabels == MoodLabel.ordered(for: .slightlyPleasant))
    }

    /// A new check-in (the entry has no mood) can be saved as it opens: Neutral with no words is a mood too.
    @Test func newCheckInCanBeSavedAsItIs() {
        let model = MoodSheetModel(current: nil)
        #expect(model.hasChanges)
        #expect(model.result == MoodCheckIn(valence: .neutral))
        #expect(model.result.extra == Extra(kind: "mood", text: "Neutral"))
        model.valence = .slightlyPleasant
        #expect(model.hasChanges)
        model.valence = .neutral
        #expect(model.hasChanges)

        // The entry's own mood: Save is on only after a change.
        let existing = MoodSheetModel(current: MoodCheckIn(valence: .neutral))
        #expect(!existing.hasChanges)
        existing.valence = .pleasant
        #expect(existing.hasChanges)
        existing.valence = .neutral
        #expect(!existing.hasChanges)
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

    /// A suggested mood (the review list's Change) opens picked in a new check-in: Save is on as it opens, and there is
    /// no "Remove mood". An entry's own mood is never replaced by a suggestion.
    @Test func preselectsASuggestion() {
        let suggested = MoodCheckIn(valence: .slightlyUnpleasant, labels: [.drained], associations: [.work])
        let model = MoodSheetModel(current: nil)
        model.preselect(suggested)
        #expect(model.valence == .slightlyUnpleasant)
        #expect(model.labels == [.drained])
        #expect(model.associations == [.work])
        #expect(!model.hasMood)
        #expect(model.hasChanges)
        #expect(model.result == suggested)
        model.toggle(.stressed)
        #expect(model.result.extra.text == "Drained, Stressed · Work")

        let existing = MoodSheetModel(current: MoodCheckIn(valence: .pleasant, labels: [.happy]))
        existing.preselect(suggested)
        #expect(existing.valence == .pleasant)
        #expect(existing.labels == [.happy])
        #expect(existing.associations.isEmpty)
        #expect(!existing.hasChanges)
    }

    /// The model's mood is picked only when the user did nothing while it read: any move of the slider or tap on a word
    /// or an impact (also one undone again) keeps the sheet as the user left it.
    @Test func suggestionAfterAUserActionIsNotPicked() async {
        let suggested = MoodSuggestion(
            checkIn: MoodCheckIn(valence: .slightlyUnpleasant, labels: [.drained], associations: [.work]),
            confidence: .medium)

        let untouched = MoodSheetModel(current: nil) { suggested }
        await untouched.suggest()
        #expect(untouched.result == suggested.checkIn)

        let slid = MoodSheetModel(current: nil) { suggested }
        slid.valence = .pleasant
        slid.valence = .neutral
        await slid.suggest()
        #expect(!slid.isSuggesting)
        #expect(slid.result == MoodCheckIn(valence: .neutral))

        let word = MoodSheetModel(current: nil) { suggested }
        word.toggle(.calm)
        word.toggle(.calm)
        await word.suggest()
        #expect(word.result == MoodCheckIn(valence: .neutral))

        let impact = MoodSheetModel(current: nil) { suggested }
        impact.toggle(MoodAssociation.family)
        impact.toggle(MoodAssociation.family)
        await impact.suggest()
        #expect(impact.result == MoodCheckIn(valence: .neutral))
    }
}
