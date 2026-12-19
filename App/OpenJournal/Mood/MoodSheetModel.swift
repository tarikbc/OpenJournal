import Foundation
import Observation
import OpenJournalCore

/// The mood sheet's state: how pleasant the day felt (seven steps), the feeling words and what had the biggest impact,
/// in the order picked. A new check-in starts at Neutral with nothing picked; an entry's mood (`EditorDraft.mood`)
/// opens with its words picked, and its words that are not Apple's (an import's) are kept as text after them. A new
/// check-in can be saved as it opens (Neutral with no words); for an entry's mood Save is on only after a change
/// (`hasChanges`), so opening the sheet never changes the entry. A new check-in can open with a suggestion from Apple's
/// on-device model (`suggestion`): the sheet says "Suggesting a mood…" until the answer comes, then picks it; with no
/// answer (an error, Apple Intelligence off) it stays as it is, with no message. A suggestion the sheet showed is
/// reported (`onSuggestionShown`), so the app offers no Done line for it later. Nothing here is stored or logged.
@MainActor @Observable
final class MoodSheetModel: Identifiable {
    var valence: MoodValence {
        didSet { userChanged = true }
    }
    /// The feeling words picked, in the order picked.
    var labels: [MoodLabel]
    /// What had the biggest impact, in the order picked.
    var associations: [MoodAssociation]
    /// The entry's feeling words that are not Apple's: kept as they are.
    let otherLabels: [String]
    /// The entry's impact words that are not Apple's: kept as they are.
    let otherAssociations: [String]
    /// The check-in the sheet opened with: the entry's mood, or a new Neutral one with nothing picked.
    @ObservationIgnored private let start: MoodCheckIn
    /// The entry already has a mood: the sheet offers "Remove mood".
    let hasMood: Bool
    /// The model reads the entry: the sheet says "Suggesting a mood…" (`MoodSuggestionsCopy.suggesting`).
    private(set) var isSuggesting: Bool
    /// Asks the model once (`suggest()`); nil after that, and for an entry's own mood.
    @ObservationIgnored private var suggestion: (@Sendable () async -> MoodSuggestion?)?
    /// The user moved the slider or tapped a word or an impact (also one undone again): a suggestion that comes later is
    /// not picked.
    @ObservationIgnored private var userChanged = false
    /// The sheet showed the model's mood (`suggest()` picked it).
    @ObservationIgnored private let onSuggestionShown: (@MainActor () -> Void)?

    /// `suggestion`: asks Apple's on-device model for the entry's mood (nil for no answer). Only a new check-in (no
    /// `current`) asks. `onSuggestionShown`: the sheet showed its answer (also when the user then cancels).
    init(
        current: MoodCheckIn?, suggestion: (@Sendable () async -> MoodSuggestion?)? = nil,
        onSuggestionShown: (@MainActor () -> Void)? = nil
    ) {
        let start = current ?? MoodCheckIn(valence: .neutral)
        self.start = start
        hasMood = current != nil
        valence = start.valence
        labels = start.labels
        associations = start.associations
        otherLabels = start.otherLabels
        otherAssociations = start.otherAssociations
        self.suggestion = current == nil ? suggestion : nil
        isSuggesting = current == nil && suggestion != nil
        self.onSuggestionShown = onSuggestionShown
        userChanged = false
    }

    /// The sheet shows: asks the model once and picks its mood (`preselect`), unless the user did anything meanwhile
    /// (`userChanged`) or the sheet closed (its task is cancelled). No answer leaves the sheet as it is; the answer is
    /// not kept anywhere else. A picked answer is reported (`onSuggestionShown`).
    func suggest() async {
        guard let suggestion else { return }
        self.suggestion = nil
        let answer = await suggestion()
        isSuggesting = false
        guard let answer, !userChanged, !Task.isCancelled else { return }
        preselect(answer.checkIn)
        onSuggestionShown?()
    }

    /// Picks a suggested mood (its valence, words and impacts) in a new check-in, as if the user had picked it; the user
    /// can still change it or Cancel. An entry's own mood is never replaced: then it does nothing.
    func preselect(_ suggested: MoodCheckIn) {
        guard !hasMood else { return }
        // Not the user's own change.
        let changed = userChanged
        valence = suggested.valence
        userChanged = changed
        labels = suggested.labels
        associations = suggested.associations
    }

    /// Every feeling word, the ones of the chosen side first (`MoodLabel.ordered(for:)`).
    var orderedLabels: [MoodLabel] { MoodLabel.ordered(for: valence) }

    /// Picks the word at the end, or takes it out when it is picked.
    func toggle(_ label: MoodLabel) {
        userChanged = true
        if let index = labels.firstIndex(of: label) {
            labels.remove(at: index)
        } else {
            labels.append(label)
        }
    }

    /// Picks the impact at the end, or takes it out when it is picked.
    func toggle(_ association: MoodAssociation) {
        userChanged = true
        if let index = associations.firstIndex(of: association) {
            associations.remove(at: index)
        } else {
            associations.append(association)
        }
    }

    /// The check-in that Save gives: the picks, then the kept words.
    var result: MoodCheckIn {
        MoodCheckIn(
            valence: valence, labels: labels, associations: associations, otherLabels: otherLabels,
            otherAssociations: otherAssociations)
    }

    /// Save is on: a new check-in (the entry has no mood), or a check-in that differs from the entry's mood.
    var hasChanges: Bool { !hasMood || result != start }
}
