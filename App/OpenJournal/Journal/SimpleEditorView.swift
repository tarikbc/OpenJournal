import OpenJournalCore
import SwiftUI

/// A plain editor for one entry. A later plan replaces it with the designed editor. It shows the entry's photos and
/// places simply, and adds more from Today's photos.
struct SimpleEditorView: View {
    let isNew: Bool
    let onSaved: () -> Void
    /// Makes the Today's photos model for a day; nil hides the button.
    let makeTodayPhotos: ((String) -> TodayPhotosModel)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft: EditorDraft
    @State private var saveFailed = false
    @State private var confirmDiscard = false
    @State private var todayPhotos: TodayPhotosModel?

    /// `start`: the picks of Today's photos for a new entry (its day, photos and places).
    init(
        repository: JournalRepository, entry: Entry?, start: TodaySelection? = nil,
        makeTodayPhotos: ((String) -> TodayPhotosModel)? = nil, onSaved: @escaping () -> Void
    ) {
        isNew = entry == nil
        self.onSaved = onSaved
        self.makeTodayPhotos = makeTodayPhotos
        _draft = State(
            initialValue: EditorDraft(
                repository: repository, entry: entry, day: start?.day, media: start?.media ?? [],
                places: start?.places ?? []))
    }

    var body: some View {
        @Bindable var draft = draft
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                DatePicker("Day", selection: $draft.day, displayedComponents: .date)
                if !draft.media.isEmpty || !draft.places.isEmpty {
                    EditorAttachments(media: draft.media, places: draft.places)
                }
                TextField("Title", text: $draft.title)
                    .font(.title3.bold())
                    .accessibilityIdentifier("entryTitleField")
                TextEditor(text: $draft.text)
                    .accessibilityIdentifier("entryBodyEditor")
            }
            .padding()
            .navigationTitle(isNew ? "New entry" : "Edit entry")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { cancel() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel")
                        .confirmationDialog(
                            "Discard changes?", isPresented: $confirmDiscard, titleVisibility: .visible
                        ) {
                            Button("Discard", role: .destructive) { dismiss() }
                            Button("Keep editing", role: .cancel) {}
                        }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { done() } label: { Image(systemName: "checkmark") }
                        .buttonStyle(.glassProminent)
                        .disabled(!draft.canFinish)
                        .accessibilityLabel("Done")
                        .accessibilityIdentifier("doneButton")
                }
                if let makeTodayPhotos {
                    ToolbarItem(placement: .bottomBar) {
                        Button {
                            todayPhotos = makeTodayPhotos(EntryDay.string(from: draft.day))
                        } label: {
                            Label("Today's photos", systemImage: "photo.on.rectangle.angled")
                        }
                        .accessibilityIdentifier("editorTodayPhotosButton")
                    }
                }
            }
            .sheet(item: $todayPhotos) { model in
                TodayPhotosView(model: model) { selection in
                    draft.add(media: selection.media, places: selection.places)
                }
            }
            .alert("Could not save", isPresented: $saveFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Your text is still here. Try again.")
            }
        }
        // A swipe down must never drop typed text.
        .interactiveDismissDisabled(draft.hasUnsavedChanges)
        .onChange(of: scenePhase) { _, phase in
            Task { await draft.appPhaseChanged(phase) }
        }
    }

    private func cancel() {
        switch draft.cancel() {
        case .close: dismiss()
        case .askToDiscard: confirmDiscard = true
        }
    }

    private func done() {
        Task {
            switch await draft.finish() {
            case .saved:
                dismiss()
                onSaved()
            case .failed:
                saveFailed = true
            case .ignored:
                break
            }
        }
    }
}

/// The entry's photos in a row, and its places, as the plain editor shows them.
struct EditorAttachments: View {
    let media: [MediaRef]
    let places: [Place]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !media.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(media.enumerated()), id: \.offset) { _, ref in
                            MediaImageView(ref: ref, size: .thumbnail)
                                .frame(width: 64, height: 64)
                                .clipShape(.rect(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
                .scrollClipDisabled()
            }
            if !places.isEmpty {
                Label(places.map(\.name).joined(separator: " · "), systemImage: "mappin.and.ellipse")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Text(Self.summary(media: media, places: places))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("editorMediaSummary")
        }
    }

    /// "3 photos · 1 place".
    static func summary(media: [MediaRef], places: [Place]) -> String {
        let videos = media.filter { $0.type == .video }.count
        let photos = media.count - videos
        return [
            photos > 0 ? TodayPhotosModel.plural(photos, "photo") : nil,
            videos > 0 ? TodayPhotosModel.plural(videos, "video") : nil,
            places.isEmpty ? nil : TodayPhotosModel.plural(places.count, "place"),
        ].compactMap { $0 }.joined(separator: " · ")
    }
}
