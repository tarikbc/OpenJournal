import OpenJournalCore
import SwiftUI

/// The entries of a pin or a group of pins on the Places page, newest journal day first: the first photo or video (or
/// a quiet tile), the title (or the start of the text) and the date. A row gives its entry to `open`.
struct PlaceEntriesSheet: View {
    let entries: [Entry]
    /// Today's journal day, for the rows' content.
    let today: String
    let open: (UUID) -> Void

    var body: some View {
        NavigationStack {
            List(entries, id: \.id) { entry in
                Button { open(entry.id) } label: {
                    PlaceEntryRow(entry: entry, content: EntryCardContent(entry: entry, today: today))
                }
                .accessibilityIdentifier("placeEntryRow")
            }
            .listStyle(.plain)
            .navigationTitle(CalendarCopy.entryCount(entries.count))
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("placeEntriesSheet")
        }
    }
}

/// One entry of a place (`EntryListRow`, as in search): the title, or the start of the text when there is none, and
/// the long date ("16 December 2026"; none under a title that is the day's default).
private struct PlaceEntryRow: View {
    let entry: Entry
    let content: EntryCardContent

    var body: some View {
        EntryListRow(
            media: entry.media.first, tileSymbol: entry.places.isEmpty ? "text.alignleft" : "mappin.and.ellipse",
            title: content.title.map { AttributedString($0) },
            footer: EntryListRow.footer(day: entry.day, title: entry.title),
            text: content.title == nil ? MarkdownRendering.attributed(content.preview) : AttributedString())
    }
}
