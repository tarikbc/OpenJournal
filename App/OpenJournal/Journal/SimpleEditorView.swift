import OpenJournalCore
import SwiftUI

/// A plain editor for one entry. A later plan replaces it with the designed editor.
struct SimpleEditorView: View {
    let isNew: Bool
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft: EditorDraft
    @State private var saveFailed = false
    @State private var confirmDiscard = false

    init(repository: JournalRepository, entry: Entry?, onSaved: @escaping () -> Void) {
        isNew = entry == nil
        self.onSaved = onSaved
        _draft = State(initialValue: EditorDraft(repository: repository, entry: entry))
    }

    var body: some View {
        @Bindable var draft = draft
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                DatePicker("Day", selection: $draft.day, displayedComponents: .date)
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
