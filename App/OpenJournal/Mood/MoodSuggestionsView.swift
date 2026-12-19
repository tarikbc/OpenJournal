import OpenJournalCore
import SwiftUI

/// "Suggest moods" (from Stats › Moods and Settings › Journal): what the run does and Start; while it runs, the
/// progress and Stop; then the result and the review list (after Stop, Start goes on with the entries not read). Each row shows the entry's day, title and the proposed
/// mood, with Accept, Change (the mood sheet, with the suggestion picked) and Skip. A row whose entry changed since the
/// list says so (VoiceOver reads it out), then goes. With Apple Intelligence unavailable the page only says how to turn it on.
/// The lock clears the run (the page shows nothing more) and closes the page with the timeline or Settings.
struct MoodSuggestionsView: View {
    let run: MoodSuggestionRun

    /// The review row open in the mood sheet.
    @State private var changing: ReviewChange?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            Section { status }
            if showsReview, !run.review.isEmpty {
                Section {
                    ForEach(run.review) { item in
                        ReviewRow(
                            item: item, isChanged: run.changedSince.contains(item.id),
                            accept: { Task { await run.accept(item) } },
                            change: { changing = ReviewChange(item: item) },
                            skip: { run.skip(item) })
                    }
                }
            }
        }
        .navigationTitle(MoodSuggestionsCopy.title)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("moodSuggestionsPage")
        .animation(.snappy, value: run.review.map(\.id))
        .onAppear {
            run.pageAppeared()
            run.refreshAvailability()
        }
        // The screen stays awake for a run only while this page shows.
        .onDisappear { run.pageDisappeared() }
        // Back from the Settings app, Apple Intelligence may be on now.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { run.refreshAvailability() }
        }
        .sheet(item: $changing) { change in
            MoodSheet(
                model: change.model,
                onSave: { checkIn in Task { await run.change(change.item, to: checkIn) } },
                onRemove: {})
        }
    }

    private var showsReview: Bool {
        switch run.state {
        case .running, .stopped, .finished: true
        case .idle, .unavailable, .nothingToRead: false
        }
    }

    @ViewBuilder private var status: some View {
        switch run.state {
        case .idle:
            Text(MoodSuggestionsCopy.intro)
                .fixedSize(horizontal: false, vertical: true)
            Button("Start") { run.start() }
                .accessibilityIdentifier("suggestMoodsStart")
        case .unavailable(let message):
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("suggestMoodsUnavailable")
        case .running(let done, let total):
            VStack(alignment: .leading, spacing: 10) {
                Text(MoodSuggestionsCopy.reading(done: done, total: total))
                    .monospacedDigit()
                    .accessibilityIdentifier("suggestMoodsProgress")
                ProgressView(value: Double(done), total: Double(max(total, 1)))
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 4)
            Button("Stop", role: .destructive) { run.cancel() }
                .accessibilityIdentifier("suggestMoodsStop")
        case .stopped(let saved, let review, let left):
            Text(MoodSuggestionsCopy.stoppedSummary(saved: saved, review: review, left: left))
                .monospacedDigit()
                .accessibilityIdentifier("suggestMoodsSummary")
            Button("Start") { run.start() }
                .accessibilityIdentifier("suggestMoodsStart")
        case .finished(let saved, let review, let skipped):
            Text(MoodSuggestionsCopy.summary(saved: saved, review: review, skipped: skipped))
                .monospacedDigit()
                .accessibilityIdentifier("suggestMoodsSummary")
            Button("Start") { run.start() }
                .accessibilityIdentifier("suggestMoodsStart")
        case .nothingToRead:
            Text(MoodSuggestionsCopy.nothingToRead)
                .accessibilityIdentifier("suggestMoodsSummary")
            Button("Start") { run.start() }
                .accessibilityIdentifier("suggestMoodsStart")
        }
    }
}

/// A review row open in the mood sheet: a new check-in with the suggestion picked.
private struct ReviewChange: Identifiable {
    let item: MoodSuggestionRun.ReviewItem
    let model: MoodSheetModel

    @MainActor init(item: MoodSuggestionRun.ReviewItem) {
        self.item = item
        model = MoodSheetModel(current: nil)
        model.preselect(item.suggestion.checkIn)
    }

    var id: UUID { item.id }
}

/// One suggestion to check: the entry's day, its title, the proposed mood, and Accept, Change, Skip (or the note that
/// the entry changed since the list).
private struct ReviewRow: View {
    let item: MoodSuggestionRun.ReviewItem
    let isChanged: Bool
    let accept: () -> Void
    let change: () -> Void
    let skip: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(EntryDay.longTitle(item.day))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let title = item.title {
                Text(title)
                    .font(.headline)
            }
            MoodChip(text: item.suggestion.checkIn.extra.text)
            if isChanged {
                Text(MoodSuggestionsCopy.changedSince)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("reviewChanged-\(item.id.uuidString)")
                    // VoiceOver says it before the row goes.
                    .onAppear { AccessibilityNotification.Announcement(MoodSuggestionsCopy.changedSince).post() }
            } else {
                HStack(spacing: 8) {
                    Button("Accept", action: accept)
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("reviewAccept-\(item.id.uuidString)")
                    Button("Change", action: change)
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("reviewChange-\(item.id.uuidString)")
                    Button("Skip", action: skip)
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("reviewSkip-\(item.id.uuidString)")
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reviewRow-\(item.id.uuidString)")
    }
}
