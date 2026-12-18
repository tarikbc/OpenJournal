import OpenJournalCore
import SwiftUI

/// The banner of a conflict copy in the reading view: the entry changed on two devices and OpenJournal kept both. The
/// two versions are merged by hand: "Show the other version" opens the entry it conflicted with (hidden when that
/// entry is gone), and "Remove the mark" makes the copy a normal entry.
struct ConflictBanner: View {
    /// The entry this copy conflicted with, when the journal still holds it.
    let otherVersionID: UUID?
    /// True while "Remove the mark" runs: a second tap does nothing.
    let isRemoving: Bool
    let removeMark: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Conflict copy", systemImage: EntryBadge.conflictCopy.systemImage)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("This entry changed on two devices. OpenJournal kept both versions.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.orange.opacity(0.14), in: .rect(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conflictBanner")
    }

    @ViewBuilder private var buttons: some View {
        if let otherVersionID {
            NavigationLink(value: TimelineRoute.entry(otherVersionID)) {
                Text("Show the other version")
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("showOtherVersionButton")
        }
        Button("Remove the mark", action: removeMark)
            .buttonStyle(.bordered)
            .disabled(isRemoving)
            .accessibilityIdentifier("removeConflictMarkButton")
    }

    /// The entry `entry` is a conflict copy of (`Entry.conflictOf`), if `entries` still holds it. Nil for an entry
    /// that is not a copy, and when the original was deleted (the button is hidden then).
    static func otherVersion(of entry: Entry, in entries: [Entry]) -> Entry? {
        guard let original = entry.conflictOf else { return nil }
        return entries.first { $0.id == original }
    }
}

extension JournalRepository {
    /// Makes the conflict copy `entry` (as shown) a normal entry: the same entry without `conflictOf`, stored as a
    /// local edit that syncs. It never makes another copy: when the stored entry changed since it was shown, it throws
    /// `JournalRepositoryError.changedSinceShown` and changes nothing (`replace(_:with:)`).
    @discardableResult
    func removeConflictMark(_ entry: Entry) async throws -> Entry {
        var unmarked = entry
        unmarked.conflictOf = nil
        return try await replace(entry, with: unmarked)
    }
}
