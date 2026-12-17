import OpenJournalCore
import SwiftUI

/// A plain editor for one entry. A later plan replaces it with the designed editor.
struct SimpleEditorView: View {
    let repository: JournalRepository
    /// The entry the editor opened, `nil` for a new one. It is the `original` of the first save.
    let entry: Entry?
    let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var day: Date
    @State private var title: String
    @State private var text: String
    @State private var isSaving = false
    @State private var saveFailed = false

    init(repository: JournalRepository, entry: Entry?, onSaved: @escaping () -> Void) {
        self.repository = repository
        self.entry = entry
        self.onSaved = onSaved
        _day = State(initialValue: entry.flatMap { EntryDay.date(from: $0.day) } ?? Date())
        _title = State(initialValue: entry?.title ?? "")
        _text = State(initialValue: entry?.body ?? "")
    }

    private var canSave: Bool {
        !isSaving && !(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                DatePicker("Day", selection: $day, displayedComponents: .date)
                TextField("Title", text: $title)
                    .font(.title3.bold())
                    .accessibilityIdentifier("entryTitleField")
                TextEditor(text: $text)
                    .accessibilityIdentifier("entryBodyEditor")
            }
            .padding()
            .navigationTitle(entry == nil ? "New entry" : "Edit entry")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { save() } label: { Image(systemName: "checkmark") }
                        .buttonStyle(.glassProminent)
                        .disabled(!canSave)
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
    }

    private func save() {
        isSaving = true
        let edited = makeEntry()
        Task {
            do {
                _ = try await repository.save(edited, original: entry)
                dismiss()
                onSaved()
            } catch {
                saveFailed = true
            }
            isSaving = false
        }
    }

    private func makeEntry() -> Entry {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let dayString = EntryDay.string(from: day)
        if var edited = entry {
            if edited.day != dayString { edited.day = dayString }
            edited.title = trimmed.isEmpty ? nil : trimmed
            edited.body = text
            return edited
        }
        let now = Date()
        return Entry(
            id: UUID(), day: dayString, timeZone: TimeZone.current.identifier,
            createdAt: now, updatedAt: now, title: trimmed.isEmpty ? nil : trimmed, body: text)
    }
}
