import OpenJournalCore
import SwiftUI

/// A simple list of entries. A later plan replaces it with the designed collage cards.
struct JournalListView: View {
    let model: AppModel

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let entry: Entry?
        /// The picks of Today's photos for a new entry.
        var start: TodaySelection?
    }

    @State private var editor: EditorTarget?
    @State private var addresses: AddressesModel?
    /// Today's photos, opened by "+" before the editor.
    @State private var todayPhotos: TodayPhotosModel?
    /// The editor to open once Today's photos has closed (Add or Skip).
    @State private var editorAfterPhotos: EditorTarget?

    var body: some View {
        NavigationStack {
            Group {
                if let repository = model.repository {
                    list(repository)
                } else {
                    Color.clear
                }
            }
            .navigationTitle("Journal")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { addresses = model.makeAddressesModel() } label: {
                        Image(systemName: "network")
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel("Addresses")
                    .accessibilityIdentifier("addressesButton")
                }
                ToolbarItem(placement: .bottomBar) {
                    Button { newEntry() } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.glassProminent)
                    .accessibilityLabel("New entry")
                    .accessibilityIdentifier("newEntryButton")
                }
            }
            .sheet(item: $addresses) { addresses in
                AddressesView(model: addresses)
            }
            .sheet(item: $todayPhotos, onDismiss: openEditorAfterPhotos) { today in
                TodayPhotosView(model: today) { selection in
                    editorAfterPhotos = EditorTarget(entry: nil, start: selection)
                }
            }
            .sheet(item: $editor) { target in
                if let repository = model.repository {
                    EditorView(
                        repository: repository, entry: target.entry, start: target.start,
                        services: model.editorServices()
                    ) {
                        model.startSync()
                    }
                }
            }
        }
        // The iPhone locked while the editor was open: its draft was saved (N1); open it again after the unlock.
        .task { resumeEditor() }
    }

    private func resumeEditor() {
        guard let id = model.takeResumeEntryID(),
            let entry = model.repository?.entries.first(where: { $0.id == id })
        else { return }
        editor = EditorTarget(entry: entry)
    }

    /// "+" opens Today's photos on the journal day first; Add or Skip opens the editor after it.
    private func newEntry() {
        editorAfterPhotos = nil
        todayPhotos = model.makeTodayPhotosModel(day: EntryDay.journalDay(for: Date()), purpose: .newEntry)
    }

    private func openEditorAfterPhotos() {
        guard let next = editorAfterPhotos else { return }
        editorAfterPhotos = nil
        editor = next
    }

    private func list(_ repository: JournalRepository) -> some View {
        List {
            if let note = model.syncNote {
                Label(note.text, systemImage: note.systemImage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(repository.entries, id: \.id) { entry in
                Button { editor = EditorTarget(entry: entry) } label: {
                    row(entry, unsynced: repository.unsyncedIDs.contains(entry.id))
                }
                .buttonStyle(.plain)
            }
        }
        .overlay {
            if repository.entries.isEmpty {
                ContentUnavailableView("No entries yet", systemImage: "book", description: Text("Tap + to write."))
            }
        }
        .refreshable { await model.refresh() }
    }

    private func row(_ entry: Entry, unsynced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(Self.headline(entry))
                .font(.headline)
                .lineLimit(2)
            HStack {
                Text(Self.dayText(entry.day))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if unsynced {
                    Text("Not synced")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: .capsule)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }

    /// The title, or the first line of the text.
    static func headline(_ entry: Entry) -> String {
        if let title = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        let first = entry.body.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return first.isEmpty ? "Untitled" : first
    }

    static func dayText(_ day: String) -> String {
        guard let date = EntryDay.date(from: day) else { return day }
        return date.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
    }
}

/// Converts between `Entry.day` ("yyyy-MM-dd") and a `Date` at local noon. Noon keeps the day right in zones
/// where DST skips midnight.
enum EntryDay {
    private static func calendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    static func date(from day: String) -> Date? {
        let parts = day.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
            let year = Int(parts[0]), let month = Int(parts[1]), let dayOfMonth = Int(parts[2])
        else { return nil }
        let calendar = calendar()
        let components = DateComponents(year: year, month: month, day: dayOfMonth, hour: 12)
        guard let date = calendar.date(from: components) else { return nil }
        // Reject 2026-02-31 and the like: the date must read back as the same day.
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        guard back.year == year, back.month == month, back.day == dayOfMonth else { return nil }
        return date
    }

    static func string(from date: Date) -> String {
        let c = calendar().dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    /// The hour a journal day ends. An entry is about a day, not about the moment it is written: an entry started
    /// before this hour belongs to the day before, because it is the evening entry written after midnight.
    static let dayEndsAtHour = 5

    /// The day a new entry started at `now` is about (see `dayEndsAtHour`).
    static func journalDay(for now: Date) -> String {
        let calendar = calendar()
        guard calendar.component(.hour, from: now) < dayEndsAtHour,
            let dayBefore = calendar.date(byAdding: .day, value: -1, to: now)
        else { return string(from: now) }
        return string(from: dayBefore)
    }
}
