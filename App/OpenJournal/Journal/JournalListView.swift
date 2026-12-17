import OpenJournalCore
import SwiftUI

/// A simple list of entries. A later plan replaces it with the designed collage cards.
struct JournalListView: View {
    let model: AppModel

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let entry: Entry?
    }

    @State private var editor: EditorTarget?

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
                ToolbarItem(placement: .bottomBar) {
                    Button { editor = EditorTarget(entry: nil) } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.glassProminent)
                    .accessibilityLabel("New entry")
                    .accessibilityIdentifier("newEntryButton")
                }
            }
            .sheet(item: $editor) { target in
                if let repository = model.repository {
                    SimpleEditorView(repository: repository, entry: target.entry) {
                        model.startSync()
                    }
                }
            }
        }
    }

    private func list(_ repository: JournalRepository) -> some View {
        List {
            if model.lastSyncError != nil {
                Label("Offline", systemImage: "wifi.slash")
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

/// Converts between `Entry.day` ("yyyy-MM-dd") and a `Date` at local noon.
enum EntryDay {
    private static func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    static func date(from day: String) -> Date? { formatter().date(from: day) }
    static func string(from date: Date) -> String { formatter().string(from: date) }
}
