import OpenJournalCore
import SwiftUI

/// Settings › Journal › Templates: the templates by name. A tap opens one (`TemplateEditorView`), a swipe deletes it,
/// and "+" adds "New template" and opens it. "Restore built-in templates" asks first, then brings the built-ins back as
/// they first were.
/// The lock empties the list (the model is cleared) and closes Settings with it.
struct TemplatesView: View {
    let model: TemplatesModel

    /// The template that "+" added, open in its editor.
    @State private var added: UUID?
    @State private var saveFailed = false
    @State private var confirmRestore = false

    var body: some View {
        Form {
            Section {
                ForEach(model.templates) { template in
                    NavigationLink(template.name) { TemplateEditorView(model: model, id: template.id) }
                }
                .onDelete(perform: delete)
            } footer: {
                Text(TemplatesCopy.footer)
            }
            Section {
                Button("Restore built-in templates") { confirmRestore = true }
                    .accessibilityIdentifier("restoreTemplatesButton")
                    .confirmationDialog(
                        "Restore built-in templates", isPresented: $confirmRestore, titleVisibility: .hidden
                    ) {
                        Button("Restore", role: .destructive, action: restore)
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(TemplatesCopy.restoreMessage)
                    }
            }
        }
        .navigationTitle("Templates")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: add) { Image(systemName: "plus") }
                    .accessibilityLabel(TemplatesModel.newName)
                    .accessibilityIdentifier("addTemplateButton")
            }
        }
        .navigationDestination(item: $added) { id in TemplateEditorView(model: model, id: id) }
        .alert("Could not save", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func add() {
        let template = JournalTemplate(id: UUID(), name: TemplatesModel.newName, body: "")
        run {
            try await model.save(template)
            added = template.id
        }
    }

    private func delete(_ offsets: IndexSet) {
        let ids = Self.ids(at: offsets, in: model.templates)
        guard !ids.isEmpty else { return }
        run {
            for id in ids { try await model.delete(id) }
        }
    }

    /// The ids of the templates at `offsets` (a swipe's rows). An offset that is no longer in the list (the list
    /// changed since the swipe, for example at the lock) is left out.
    static func ids(at offsets: IndexSet, in templates: [JournalTemplate]) -> [UUID] {
        offsets.compactMap { templates.indices.contains($0) ? templates[$0].id : nil }
    }

    private func restore() {
        run { try await model.restoreBuiltIns() }
    }

    /// A change of the file. A failed write says so; after the lock nothing is written and nothing is said (Settings
    /// is closing).
    private func run(_ change: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await change()
            } catch TemplatesError.locked {
            } catch {
                saveFailed = true
            }
        }
    }
}

/// The words of Settings › Journal › Templates.
enum TemplatesCopy {
    static let footer = "Templates stay on this iPhone, encrypted with your journal key. They do not sync."
    static let restoreMessage = "Your changes to the built-in templates will be replaced."
}
