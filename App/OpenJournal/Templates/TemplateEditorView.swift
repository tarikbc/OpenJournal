import OpenJournalCore
import SwiftUI

/// One template: its name (one line, up to 60 characters), its text in the rich editor (bullets, bold and italic, as
/// in an entry; Text style in the bar), and "Default for new entries". The name and the text are saved when the page
/// closes and when the app leaves the foreground (not after the lock); the default is stored at once (its id only).
struct TemplateEditorView: View {
    let model: TemplatesModel
    let id: UUID

    @Environment(\.scenePhase) private var scenePhase
    /// The text's height grows with the text size.
    @ScaledMetric(relativeTo: .body) private var textHeight: CGFloat = 220
    @State private var name: String
    @State private var text: String
    @State private var editor = RichTextController(identifier: "templateBodyEditor", label: "Template text")
    @State private var saveFailed = false

    init(model: TemplatesModel, id: UUID) {
        self.model = model
        self.id = id
        let template = model.templates.first { $0.id == id }
        _name = State(initialValue: template?.name ?? "")
        _text = State(initialValue: template?.body ?? "")
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
                    .accessibilityIdentifier("templateNameField")
                    .onChange(of: name) { _, typed in
                        let line = TemplatesModel.typedName(typed)
                        if line != typed { name = line }
                    }
            }
            Section {
                RichTextEditor(controller: editor, markdown: text) { text = $0 }
                    .frame(minHeight: textHeight)
            }
            Section {
                Toggle("Default for new entries", isOn: defaultBinding)
                    // Topics is the default when no other one is: it cannot be turned off.
                    .disabled(id == JournalTemplate.topicsID && model.defaultID == id)
                    .accessibilityIdentifier("templateDefaultToggle")
            }
        }
        .navigationTitle("Template")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    ForEach(TextStyle.allCases, id: \.self) { style in
                        Toggle(isOn: styleBinding(style)) {
                            Label(style.title, systemImage: style.systemImage)
                        }
                    }
                } label: {
                    Image(systemName: "textformat")
                }
                .menuOrder(.fixed)
                .accessibilityLabel("Text style")
                .accessibilityIdentifier("templateTextStyleButton")
            }
        }
        .alert("Could not save", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        }
        .onDisappear(perform: save)
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { save() }
        }
    }

    /// On: this template is the default. Off: Topics is again.
    private var defaultBinding: Binding<Bool> {
        Binding(
            get: { model.defaultID == id },
            set: { on in
                if on {
                    model.defaultID = id
                } else if model.defaultID == id {
                    model.defaultID = JournalTemplate.topicsID
                }
            })
    }

    private func styleBinding(_ style: TextStyle) -> Binding<Bool> {
        Binding(
            get: { editor.activeStyles.contains(style) },
            set: { _ in editor.toggle(style) })
    }

    /// Saves a changed name or text. Nothing after the lock (the model is empty then), and nothing unchanged.
    private func save() {
        guard let current = model.templates.first(where: { $0.id == id }) else { return }
        let cleaned = TemplatesModel.cleanName(name)
        let nameChanged = !cleaned.isEmpty && cleaned != current.name
        guard nameChanged || text != current.body else { return }
        let edited = JournalTemplate(id: id, name: name, body: text)
        let model = model
        Task {
            do {
                try await model.save(edited)
            } catch TemplatesError.locked {
            } catch {
                saveFailed = true
            }
        }
    }
}
