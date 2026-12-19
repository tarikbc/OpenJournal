import OpenJournalCore
import SwiftUI

/// A row of "Suggest moods" open to read: a suggestion to check, or a mood the run saved by itself.
enum MoodReading: Identifiable {
    case review(MoodSuggestionRun.ReviewItem)
    case saved(MoodSuggestionRun.SavedItem)

    var id: UUID {
        switch self {
        case .review(let item): item.id
        case .saved(let item): item.id
        }
    }
}

/// The entry of a "Suggest moods" row, to read before the answer: the reading view's content (`EntryReadingContent`)
/// for the entry as the journal holds it now, and at the bottom the mood with the row's buttons. A suggestion to check:
/// Accept, Change (the mood sheet with the suggestion picked) and Skip. A mood the run saved: Keep, Change (the mood
/// sheet with that mood picked; its "Remove mood" is Undo) and Undo (only the run's mood extra goes). Each answer closes
/// the sheet (also the mood sheet over it) and the list shows it. An entry that changed since the list (or was deleted)
/// gets no buttons: the sheet says so, and its row says so, then goes. The lock closes the sheet (`isCleared`).
struct MoodReadingSheet: View {
    let run: MoodSuggestionRun
    let reading: MoodReading
    /// Closes this sheet (and the mood sheet over it).
    let close: () -> Void

    /// The mood sheet over this one (Change).
    @State private var changing: MoodSheetModel?
    /// An answer was chosen: the buttons stay as they were while the sheet closes (the save changes the entry).
    @State private var answered = false

    var body: some View {
        NavigationStack {
            content
                .scrollEdgeEffectStyle(.hard, for: .bottom)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: close) { Image(systemName: "xmark") }
                            .accessibilityLabel("Close")
                            .accessibilityIdentifier("moodReadingClose")
                    }
                }
                .safeAreaBar(edge: .bottom) {
                    if !run.isCleared { answerBar }
                }
        }
        .sheet(item: $changing) { model in
            MoodSheet(model: model, onSave: saveChange, onRemove: removeMood)
        }
        // The entry changed while the sheet shows (a sync, another device): its row says so, then goes.
        .onChange(of: isChanged, initial: true) { _, changed in
            guard changed, !answered else { return }
            switch reading {
            case .review(let item): run.noteChanged(item)
            case .saved(let item): run.noteChanged(item)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if run.isCleared {
            Color.clear
        } else if let entry = run.entry(reading.id), let repository = run.repository {
            EntryReadingContent(entry: entry, repository: repository, opensMap: false)
        } else {
            EntryDeletedView()
        }
    }

    /// The entry is no longer as listed (or the row is gone): no buttons.
    private var isChanged: Bool {
        guard !run.isCleared else { return false }
        switch reading {
        case .review(let item): return !run.isUnchanged(item)
        case .saved(let item): return !run.isUnchanged(item)
        }
    }

    // MARK: The bottom bar

    private var answerBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isChanged && !answered {
                Label(MoodSuggestionsCopy.changedAfter, systemImage: "exclamationmark.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("moodReadingChanged")
                    // VoiceOver says it: the buttons are gone.
                    .onAppear { AccessibilityNotification.Announcement(MoodSuggestionsCopy.changedAfter).post() }
            } else {
                HStack(spacing: 8) {
                    Text(caption)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    MoodChip(text: mood.extra.text)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("moodReadingMood")
                buttons
                    .disabled(answered)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: 8) {
            switch reading {
            case .review(let item):
                barButton("Accept", id: "moodReadingAccept", prominent: true) {
                    answer { await run.accept(item) }
                }
                barButton("Change", id: "moodReadingChange") { openMoodSheet() }
                barButton("Skip", id: "moodReadingSkip") {
                    answered = true
                    close()
                    run.skip(item)
                }
            case .saved(let item):
                barButton(MoodSuggestionsCopy.keep, id: "moodReadingKeep", prominent: true) {
                    answered = true
                    close()
                    run.keep(item)
                }
                barButton("Change", id: "moodReadingChange") { openMoodSheet() }
                barButton(MoodSuggestionsCopy.undo, id: "moodReadingUndo") {
                    answer { await run.undo(item) }
                }
            }
        }
        .controlSize(.large)
    }

    @ViewBuilder private func barButton(
        _ title: String, id: String, prominent: Bool = false, action: @escaping () -> Void
    ) -> some View {
        let button = Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier(id)
        if prominent {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.glass)
        }
    }

    // MARK: Answers

    /// The row's mood: the suggestion, or the mood the run saved.
    private var mood: MoodCheckIn {
        switch reading {
        case .review(let item): item.suggestion.checkIn
        case .saved(let item): item.checkIn
        }
    }

    private var caption: String {
        switch reading {
        case .review: MoodSuggestionsCopy.suggestedMood
        case .saved: MoodSuggestionsCopy.savedAutomatically
        }
    }

    /// Closes the sheet, then saves: the list shows the answer (or that the entry changed since).
    private func answer(_ save: @escaping @MainActor () async -> Void) {
        answered = true
        close()
        Task { await save() }
    }

    /// The mood sheet: a new check-in with the suggestion picked, or the run's mood as the entry's mood.
    private func openMoodSheet() {
        switch reading {
        case .review(let item):
            let model = MoodSheetModel(current: nil)
            model.preselect(item.suggestion.checkIn)
            changing = model
        case .saved(let item):
            changing = MoodSheetModel(current: item.checkIn)
        }
    }

    /// The mood sheet's Save: both sheets close, and the check-in is saved.
    private func saveChange(_ checkIn: MoodCheckIn) {
        switch reading {
        case .review(let item): answer { await run.change(item, to: checkIn) }
        case .saved(let item): answer { await run.change(item, to: checkIn) }
        }
    }

    /// The mood sheet's "Remove mood" (only for a mood the run saved): Undo.
    private func removeMood() {
        guard case .saved(let item) = reading else { return }
        answer { await run.undo(item) }
    }
}
