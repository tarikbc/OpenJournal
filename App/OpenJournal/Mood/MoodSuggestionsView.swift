import OpenJournalCore
import SwiftUI

/// "Suggest moods" (from Stats › Moods and Settings › Journal): what the run does and Start; while it runs, the
/// progress and Stop; then the result, the review list ("To check") and the moods the run saved by itself ("Saved
/// automatically"); after Stop, Start goes on with the entries not read. Each review row shows the entry's day, title
/// and the proposed mood, with Accept, Change (the mood sheet, with the suggestion picked) and Skip; a tap on the row (or
/// its "Read" button) opens the entry to read (`MoodReadingSheet`) with the same answers. A saved row shows the day,
/// title and mood; a tap opens the entry with Keep, Change and Undo. A row whose entry changed since the list says so
/// (VoiceOver reads it out), then goes. With Apple Intelligence unavailable the page only says how to turn it on. The
/// lock clears the run (the page shows nothing more, its sheets close) and closes the page with the timeline or
/// Settings.
struct MoodSuggestionsView: View {
    let run: MoodSuggestionRun

    /// The review row open in the mood sheet.
    @State private var changing: ReviewChange?
    /// The row open to read.
    @State private var reading: MoodReading?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        List {
            Section { status }
            if showsReview, !run.review.isEmpty {
                Section {
                    ForEach(run.review) { item in
                        ReviewRow(
                            item: item, isChanged: run.changedSince.contains(item.id),
                            read: { reading = .review(item) },
                            accept: { Task { await run.accept(item) } },
                            change: { changing = ReviewChange(item: item) },
                            skip: { run.skip(item) })
                    }
                } header: {
                    Text(MoodSuggestionsCopy.toCheck)
                        .accessibilityIdentifier("suggestMoodsToCheck")
                }
            }
            if showsReview, !run.autoSaved.isEmpty {
                Section {
                    ForEach(run.autoSaved) { item in
                        SavedRow(item: item, isChanged: run.changedSince.contains(item.id)) {
                            reading = .saved(item)
                        }
                    }
                } header: {
                    Text(MoodSuggestionsCopy.savedAutomatically)
                        .accessibilityIdentifier("suggestMoodsSavedHeader")
                }
            }
        }
        .navigationTitle(MoodSuggestionsCopy.title)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("moodSuggestionsPage")
        .animation(.snappy, value: run.review.map(\.id))
        .animation(.snappy, value: run.autoSaved.map(\.id))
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
        .sheet(item: $reading) { reading in
            MoodReadingSheet(run: run, reading: reading, close: { self.reading = nil })
        }
        // The lock: the sheets close with the lists.
        .onChange(of: run.isCleared) { _, cleared in
            guard cleared else { return }
            reading = nil
            changing = nil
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
/// the entry changed since the list). A tap on the row, or on "Read" (the button VoiceOver finds), opens the entry.
private struct ReviewRow: View {
    let item: MoodSuggestionRun.ReviewItem
    let isChanged: Bool
    let read: () -> Void
    let accept: () -> Void
    let change: () -> Void
    let skip: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(EntryDay.longTitle(item.day))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                ReadButton(action: read)
                    .accessibilityIdentifier("reviewRead-\(item.id.uuidString)")
            }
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
        // The row's own buttons keep their taps; a tap anywhere else reads the entry.
        .contentShape(.rect)
        .onTapGesture(perform: read)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reviewRow-\(item.id.uuidString)")
    }
}

/// A mood the run saved by itself: the entry's day, its title and the mood (or the note that the entry changed since).
/// The row is one button: it opens the entry, with Keep, Change and Undo.
private struct SavedRow: View {
    let item: MoodSuggestionRun.SavedItem
    let isChanged: Bool
    let read: () -> Void

    var body: some View {
        Button(action: read) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(EntryDay.longTitle(item.day))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    ReadLabel()
                }
                if let title = item.title {
                    Text(title)
                        .font(.headline)
                }
                MoodChip(text: item.checkIn.extra.text)
                if isChanged {
                    Text(MoodSuggestionsCopy.changedAfter)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("savedChanged-\(item.id.uuidString)")
                        // VoiceOver says it before the row goes.
                        .onAppear { AccessibilityNotification.Announcement(MoodSuggestionsCopy.changedAfter).post() }
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("savedRow-\(item.id.uuidString)")
    }
}

/// "Read" and a chevron: the row opens the entry.
private struct ReadLabel: View {
    var body: some View {
        HStack(spacing: 3) {
            Text(MoodSuggestionsCopy.read)
            Image(systemName: "chevron.forward")
                .imageScale(.small)
                .accessibilityHidden(true)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Color.accentColor)
    }
}

/// The review row's "Read": opens the entry.
private struct ReadButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) { ReadLabel() }
            .buttonStyle(.borderless)
            .accessibilityLabel(MoodSuggestionsCopy.read)
    }
}
