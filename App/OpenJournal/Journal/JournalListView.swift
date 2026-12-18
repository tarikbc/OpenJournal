import OpenJournalCore
import SwiftUI

/// The journal (screen 1): a timeline of entry cards with collages, newest journal day first, grouped by month.
/// "+" opens Today's photos, then the editor; a card opens the reading view (screen 4). Calendar and search come with
/// plan 2b-2: the Calendar button is off until then, and no search field shows.
///
/// The timeline is lazy: only the cards on screen are drawn, with thumbnails. Entries come decrypted from the
/// repository; nothing here decrypts or logs them.
struct JournalListView: View {
    let model: AppModel

    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [UUID] = []
    /// Today's journal day: the header and the cards' "Today", "Yesterday".
    @State private var today = EntryDay.journalDay(for: Date())
    /// The editor sheet: its draft stays until the sheet's `onDismiss` has run.
    @State private var editorSheet = EditorSheet()
    @State private var addresses: AddressesModel?
    /// Today's photos, opened by "+" before the editor.
    @State private var todayPhotos: TodayPhotosModel?
    /// The picks of Today's photos (Add or Skip) for the new entry that opens once the sheet has closed.
    @State private var startAfterPhotos: TodaySelection?
    /// The entry as its card showed it when Delete was chosen (the shown-entry rule).
    @State private var deleteTarget: Entry?
    @State private var deleteProblem: EntryDeletion.Outcome?

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if let repository = model.repository {
                    timeline(repository)
                } else {
                    Color.clear
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Journal")
            .toolbar { toolbar }
            .navigationDestination(for: UUID.self) { id in
                if let repository = model.repository {
                    EntryView(
                        entryID: id, repository: repository, edit: { openEditor($0) },
                        deleted: { model.startSync() })
                }
            }
            .sheet(item: $addresses) { addresses in
                AddressesView(model: addresses)
            }
            .sheet(item: $todayPhotos, onDismiss: openEditorAfterPhotos) { today in
                TodayPhotosView(model: today) { selection in
                    startAfterPhotos = selection
                }
            }
            .sheet(
                isPresented: $editorSheet.isPresented,
                onDismiss: { [draft = editorSheet.target?.draft] in editorSheet.dismissed(draft, model: model) }
            ) {
                if let editor = editorSheet.target {
                    EditorView(draft: editor.draft, isNew: editor.isNew, services: model.editorServices()) {
                        model.startSync()
                    }
                }
            }
            .confirmationDialog(
                "Delete this entry?", isPresented: deleteDialogBinding, titleVisibility: .visible,
                presenting: deleteTarget
            ) { entry in
                Button("Delete Entry", role: .destructive) { delete(entry) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(EntryDeletion.confirmMessage)
            }
            .alert("Could not delete", isPresented: deleteProblemBinding, presenting: deleteProblem) { _ in
                Button("OK", role: .cancel) {}
            } message: { outcome in
                Text(EntryDeletion.message(outcome))
            }
        }
        // The iPhone locked while the editor was open: its draft was saved (N1); open it again after the unlock.
        .task { resumeEditor() }
        // The journal day changes at 05:00, not at midnight: check it now and then while the timeline is open.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                refreshToday()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshToday() }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .largeTitle) {
            VStack(alignment: .leading, spacing: 0) {
                Text(EntryDay.headerTitle(today).uppercased())
                    .font(.footnote.weight(.semibold))
                    .kerning(0.5)
                    .foregroundStyle(.secondary)
                Text("Journal")
                    .font(.largeTitle.bold())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("journalHeader")
        }
        ToolbarItem(placement: .topBarTrailing) {
            // The calendar comes with plan 2b-2.
            Button {} label: { Image(systemName: "calendar") }
                .disabled(true)
                .accessibilityLabel("Calendar")
                .accessibilityHint("Not available yet")
                .accessibilityIdentifier("calendarButton")
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button { addresses = model.makeAddressesModel() } label: {
                    Label("Addresses", systemImage: "network")
                }
                .accessibilityIdentifier("addressesButton")
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel("More")
            .accessibilityIdentifier("moreButton")
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button { newEntry() } label: {
                Image(systemName: "plus")
                    .font(.title3.weight(.semibold))
            }
            .buttonStyle(.glassProminent)
            .accessibilityLabel("New entry")
            .accessibilityIdentifier("newEntryButton")
        }
    }

    // MARK: Timeline

    private func timeline(_ repository: JournalRepository) -> some View {
        let sections = Timeline.sections(repository.entries, today: today)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let note = model.syncNote {
                    Label(note.text, systemImage: note.systemImage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .accessibilityIdentifier("syncNote")
                }
                ForEach(sections) { section in
                    Section {
                        ForEach(section.entries, id: \.id) { entry in
                            EntryCard(
                                entry: entry, content: EntryCardContent(entry: entry, today: today),
                                isUnsynced: repository.unsyncedIDs.contains(entry.id),
                                edit: { openEditor(entry) }, delete: { deleteTarget = entry })
                        }
                    } header: {
                        if let title = section.title {
                            Text(title)
                                .font(.title3.weight(.bold))
                                .padding(.horizontal, 8)
                                .padding(.top, 12)
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .overlay {
            if repository.entries.isEmpty {
                ContentUnavailableView("No entries yet", systemImage: "book", description: Text("Tap + to write."))
            }
        }
        .refreshable { await model.refresh() }
        .accessibilityIdentifier("timeline")
    }

    private func refreshToday() {
        let day = EntryDay.journalDay(for: Date())
        if day != today { today = day }
    }

    // MARK: Editor

    private func resumeEditor() {
        guard let id = model.takeResumeEntryID(),
            let entry = model.repository?.entries.first(where: { $0.id == id })
        else { return }
        openEditor(entry)
    }

    /// Opens the editor sheet on a draft the app registers as the open editor. One editor at a time.
    private func openEditor(_ entry: Entry?, start: TodaySelection? = nil) {
        editorSheet.open(entry, start: start, model: model)
    }

    /// "+" opens Today's photos on the journal day first; Add or Skip opens the editor after it.
    private func newEntry() {
        startAfterPhotos = nil
        todayPhotos = model.makeTodayPhotosModel(day: EntryDay.journalDay(for: Date()), purpose: .newEntry)
    }

    private func openEditorAfterPhotos() {
        guard let start = startAfterPhotos else { return }
        startAfterPhotos = nil
        openEditor(nil, start: start)
    }

    // MARK: Delete

    private func delete(_ shown: Entry) {
        guard let repository = model.repository else { return }
        Task {
            let outcome = await EntryDeletion.delete(shown, in: repository)
            if outcome == .deleted {
                path.removeAll { $0 == shown.id }
                model.startSync()
            } else {
                deleteProblem = outcome
            }
        }
    }

    private var deleteDialogBinding: Binding<Bool> {
        Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })
    }

    private var deleteProblemBinding: Binding<Bool> {
        Binding(get: { deleteProblem != nil }, set: { if !$0 { deleteProblem = nil } })
    }
}

/// The journal's editor sheet: the draft it shows, and when another editor may open.
///
/// The draft stays set until the sheet's `onDismiss` has run, and no editor opens before that: while a sheet is still
/// closing, its `onDismiss` (which captures the draft it shows) could otherwise get the newer draft and close it. The
/// `onDismiss` unregisters only the draft it captured. A viewer or a sheet over the editor never dismisses it.
@MainActor
struct EditorSheet {
    struct Target {
        /// Made and registered by the app (`AppModel.openEditor`).
        let draft: EditorDraft
        let isNew: Bool
    }

    private(set) var target: Target?
    /// The sheet's binding.
    var isPresented = false

    /// No editor sheet is up or still closing.
    var canOpen: Bool { !isPresented && target == nil }

    /// Opens an editor on `entry` (nil: a new entry with the picks in `start`) when no editor sheet is up or still
    /// closing. The app makes and registers the draft; nil while the journal is locked.
    mutating func open(_ entry: Entry?, start: TodaySelection? = nil, model: AppModel) {
        guard canOpen, let draft = model.openEditor(entry: entry, start: start) else { return }
        target = Target(draft: draft, isNew: entry == nil)
        isPresented = true
    }

    /// The sheet's `onDismiss`, with the draft it captured: the app unregisters that draft (never a newer one), then
    /// another editor may open.
    mutating func dismissed(_ draft: EditorDraft?, model: AppModel) {
        if let draft { model.editorClosed(draft) }
        if draft == nil || target?.draft === draft { target = nil }
    }
}

/// The timeline's months. A month holds its entries in the repository's order: journal day, newest first.
struct TimelineSection: Identifiable, Equatable {
    /// "2026-12".
    let id: String
    /// "November 2026"; nil for the month of today's journal day (the header already shows it).
    let title: String?
    let entries: [Entry]
}

enum Timeline {
    /// The entries by month of their journal day (`Entry.day`), newest day first; entries of one day keep their order.
    /// Never by `createdAt`: an entry written after midnight about the day before is on the day before.
    static func sections(_ entries: [Entry], today: String) -> [TimelineSection] {
        let ordered = isNewestDayFirst(entries) ? entries : sortedByDay(entries)
        var sections: [TimelineSection] = []
        var month: Substring?
        var group: [Entry] = []
        func close() {
            guard let month, !group.isEmpty else { return }
            let id = String(month)
            sections.append(
                TimelineSection(id: id, title: id == String(today.prefix(7)) ? nil : monthTitle(id), entries: group))
        }
        for entry in ordered {
            let key = entry.day.prefix(7)
            if key != month {
                close()
                month = key
                group = []
            }
            group.append(entry)
        }
        close()
        return sections
    }

    /// "December 2026" for "2026-12".
    static func monthTitle(_ id: String) -> String {
        guard let date = EntryDay.date(from: id + "-01") else { return id }
        return date.formatted(.dateTime.month(.wide).year())
    }

    private static func isNewestDayFirst(_ entries: [Entry]) -> Bool {
        zip(entries, entries.dropFirst()).allSatisfy { $0.day >= $1.day }
    }

    /// Newest day first; a stable sort, so entries of one day keep their order.
    private static func sortedByDay(_ entries: [Entry]) -> [Entry] {
        entries.enumerated()
            .sorted { $0.element.day != $1.element.day ? $0.element.day > $1.element.day : $0.offset < $1.offset }
            .map(\.element)
    }
}

/// Deleting the entry the user looked at. The repository refuses when the stored entry is no longer the one shown
/// (another device changed it, or the server holds a version this app cannot read): nothing changes then.
enum EntryDeletion {
    enum Outcome: Equatable, Sendable {
        case deleted
        /// The entry changed since it was shown; it shows its newest version now.
        case changed
        case failed
    }

    static let confirmMessage =
        "It is deleted from this iPhone now and from your other devices when they sync. Its photos stay in Immich."

    @MainActor
    static func delete(_ shown: Entry, in repository: JournalRepository) async -> Outcome {
        do {
            try await repository.delete(shown)
            return .deleted
        } catch JournalRepositoryError.changedSinceShown {
            return .changed
        } catch {
            return .failed
        }
    }

    static func message(_ outcome: Outcome) -> String {
        switch outcome {
        case .deleted: ""
        case .changed: "This entry changed on another device. Read it again, then delete it if you still want to."
        case .failed: "Try again."
        }
    }
}
