import OpenJournalCore
import SwiftUI

/// The reading view (screen 4): the collage to the top edge (tap a photo to see it full screen), the system's glass
/// Back, a grouped Edit and More (Delete); the journal day and the time it was written, chips, the title, the Markdown
/// text, the places (a card with a small Apple map for the first, chips for the rest) and the Apple Journal extras.
///
/// It shows the entry with `entryID` as the repository holds it now, so an edit or a sync shows at once. Delete uses
/// the entry as shown when Delete was chosen; the repository refuses it when the entry changed since.
struct EntryView: View {
    let entryID: UUID
    let repository: JournalRepository
    /// Opens the editor on the entry (the journal presents and registers it).
    let edit: (Entry) -> Void
    /// After a delete (the journal syncs it).
    let deleted: () -> Void

    private struct ViewerTarget: Identifiable {
        let id = UUID()
        let media: [MediaRef]
        let index: Int
    }

    @Environment(\.dismiss) private var dismiss
    @State private var viewer: ViewerTarget?
    /// The entry as shown when Delete was chosen.
    @State private var deleteTarget: Entry?
    @State private var deleteProblem: EntryDeletion.Outcome?
    @State private var didDelete = false
    /// The height of the status bar and the glass buttons over the collage.
    @State private var topInset: CGFloat = 0

    static let collageHeight: CGFloat = 380

    private var entry: Entry? {
        repository.entries.first { $0.id == entryID }
    }

    var body: some View {
        Group {
            if let entry {
                content(entry)
            } else if !didDelete {
                ContentUnavailableView(
                    "Entry deleted", systemImage: "trash",
                    description: Text("This entry is no longer in your journal."))
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topInset = $0 }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let entry {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { edit(entry) } label: { Image(systemName: "pencil") }
                        .accessibilityLabel("Edit")
                        .accessibilityIdentifier("editEntryButton")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(role: .destructive) { deleteTarget = entry } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .accessibilityIdentifier("deleteEntryButton")
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("More actions")
                    .accessibilityIdentifier("entryMoreButton")
                }
            }
        }
        .fullScreenCover(item: $viewer) { target in
            MediaViewer(media: target.media, selection: target.index)
        }
        .confirmationDialog(
            "Delete this entry?", isPresented: deleteDialogBinding, titleVisibility: .visible, presenting: deleteTarget
        ) { shown in
            Button("Delete Entry", role: .destructive) { delete(shown) }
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

    private func content(_ entry: Entry) -> some View {
        // The place has its own card below, so the collage shows only photos and videos.
        let layout = CollageLayout.make(mediaCount: entry.media.count, hasPlace: false)
        let hasCollage = layout.shape != .none
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if hasCollage {
                    CollageView(media: entry.media, place: nil, layout: layout, style: .edge, topInset: topInset) {
                        index in
                        viewer = ViewerTarget(media: entry.media, index: index)
                    }
                    .frame(height: Self.collageHeight)
                }
                article(entry)
                    .padding(.horizontal, 20)
                    .padding(.top, 20)
                    .padding(.bottom, 40)
            }
        }
        // The photos reach the top edge, under the glass buttons.
        .ignoresSafeArea(.container, edges: hasCollage ? .top : [])
        .scrollEdgeEffectHidden(hasCollage, for: .top)
        .background(Color(.systemBackground))
        .accessibilityIdentifier("entryView")
    }

    private func article(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(Self.dateLine(entry))
                .font(.footnote.weight(.semibold))
                .kerning(0.4)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("entryDateLine")
            chips(entry)
            if let title = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                Text(title)
                    .font(.title.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("entryTitle")
            }
            if !entry.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownText(entry.body)
                    .font(.body)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("entryBody")
            }
            if let first = entry.places.first {
                PlaceCard(place: first)
                    .padding(.top, 6)
            }
            if entry.places.count > 1 {
                otherPlaces(Array(entry.places.dropFirst()))
            }
            let extras = entry.extras.filter { $0.kind != "mood" }
            if !extras.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(extras.enumerated()), id: \.offset) { _, extra in
                        ExtraRow(extra: extra)
                    }
                }
                .padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func chips(_ entry: Entry) -> some View {
        let moods = entry.extras.filter { $0.kind == "mood" }.map(\.text).filter { !$0.isEmpty }
        let imported = EntryCardContent.isImported(entry)
        let unsynced = repository.unsyncedIDs.contains(entry.id)
        // "N photos still on iPhone" is on the collage.
        if !moods.isEmpty || imported || unsynced {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(moods.enumerated()), id: \.offset) { _, mood in MoodChip(text: mood) }
                    if imported { OutlineChip(text: "Imported") }
                    if unsynced { OutlineChip(text: "Not synced", systemImage: "arrow.triangle.2.circlepath") }
                }
            }
            .scrollClipDisabled()
        }
    }

    private func otherPlaces(_ places: [Place]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(places.enumerated()), id: \.offset) { _, place in
                    Label(place.name, systemImage: "mappin.and.ellipse")
                        .font(.subheadline)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemBackground), in: .capsule)
                        .accessibilityIdentifier("entryPlaceChip")
                }
            }
        }
        .scrollClipDisabled()
    }

    /// "Tuesday, 16 December 2026 · 18:42": the journal day, and the time it was written when that fits the day.
    static func dateLine(_ entry: Entry) -> String {
        [EntryDay.longTitle(entry.day), EntryDay.timeText(of: entry)].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Delete

    private func delete(_ shown: Entry) {
        Task {
            let outcome = await EntryDeletion.delete(shown, in: repository)
            if outcome == .deleted {
                didDelete = true
                deleted()
                dismiss()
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

/// The first place: a small Apple map, the name and the address.
private struct PlaceCard: View {
    let place: Place

    var body: some View {
        HStack(spacing: 12) {
            MapTile(point: GeoPoint(latitude: place.latitude, longitude: place.longitude))
                .frame(width: 72, height: 72)
                .clipShape(.rect(cornerRadius: 20, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(place.name)
                    .font(.callout.weight(.semibold))
                if let address = place.address, !address.isEmpty {
                    Text(address)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(["Place", place.name, place.address].compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("entryPlaceCard")
    }
}

/// One Apple Journal extra (a workout, activity, music, a contact): one short line in a small card.
struct ExtraRow: View {
    let extra: Extra

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: Self.systemImage(extra.kind))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
            Text(extra.text)
                .font(.subheadline)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Self.title(extra.kind)): \(extra.text)")
        .accessibilityIdentifier("entryExtra")
    }

    static func systemImage(_ kind: String) -> String {
        switch kind {
        case "workout": "figure.run"
        case "activity": "figure.walk"
        case "music": "music.note"
        case "contact": "person.crop.circle"
        case "mood": "face.smiling"
        case "weather": "cloud.sun"
        default: "sparkles"
        }
    }

    static func title(_ kind: String) -> String {
        switch kind {
        case "workout": "Workout"
        case "activity": "Activity"
        case "music": "Music"
        case "contact": "Contact"
        case "mood": "Mood"
        case "weather": "Weather"
        default: kind.prefix(1).uppercased() + kind.dropFirst()
        }
    }
}
