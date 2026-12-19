import OpenJournalCore
import SwiftUI

/// The reading view (screen 4): the collage to the top edge (tap a photo to see it full screen), the system's glass
/// Back, a grouped Edit and More (Delete); the journal day and the time it was written, chips (mood, "Imported", the
/// sync badges), the conflict banner of a conflict copy, the not-sent note, the title, the Markdown text, the places
/// (a map card for the first valid place, chips for the rest) and the Apple Journal extras. An entry with no valid
/// place gets a "Places from photos" card once Immich gives its photos' positions. Either card opens the entry map.
///
/// It shows the entry with `entryID` as the repository holds it now, so an edit or a sync shows at once. Delete uses
/// the entry as shown when Delete was chosen; the repository refuses it when the entry changed since. The content
/// itself is `EntryReadingContent`, which the "Suggest moods" reading sheet shows too.
struct EntryView: View {
    let entryID: UUID
    let repository: JournalRepository
    /// Opens the editor on the entry (the journal presents and registers it).
    let edit: (Entry) -> Void
    /// After "Remove the mark" (the journal syncs it).
    let changed: () -> Void
    /// After a delete (the journal syncs it).
    let deleted: () -> Void

    @Environment(\.dismiss) private var dismiss
    /// The entry as shown when Delete was chosen.
    @State private var deleteTarget: Entry?
    @State private var deleteProblem: EntryDeletion.Outcome?
    /// Why "Remove the mark" failed.
    @State private var markProblem: String?
    /// True while "Remove the mark" runs: a second tap would find the copy changed since it was shown.
    @State private var removingMark = false
    @State private var didDelete = false

    static let collageHeight: CGFloat = 380

    private var entry: Entry? {
        repository.entries.first { $0.id == entryID }
    }

    var body: some View {
        Group {
            if let entry {
                EntryReadingContent(
                    entry: entry, repository: repository,
                    conflictMark: .init(isRemoving: removingMark, remove: { removeMark(entry) }))
            } else if !didDelete {
                EntryDeletedView()
            }
        }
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
        .alert("Could not remove the mark", isPresented: markProblemBinding, presenting: markProblem) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in
            Text(problem)
        }
    }

    static let notSentNote = "The server did not take this version. OpenJournal tries again at each sync."

    /// The places shown as chips: all but the one on the map card.
    static func otherPlaces(_ places: [Place], card: EntryMapCard?) -> [Place] {
        guard case .place(let shown) = card, let index = places.firstIndex(of: shown) else { return places }
        var others = places
        others.remove(at: index)
        return others
    }

    /// "Tuesday, 16 December 2026 · 18:42": the journal day, and the time it was written when that fits the day.
    /// Under a title that is the day's default (`EntryDay.isDateTitle`), only the time: the title says the date.
    /// Empty: no line.
    static func dateLine(_ entry: Entry, locale: Locale = .current) -> String {
        let date = EntryDay.isDateTitle(entry.title, of: entry.day, locale: locale)
            ? nil : EntryDay.longTitle(entry.day, locale: locale)
        return [date, EntryDay.timeText(of: entry)].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Conflict copy

    /// "Remove the mark" on the copy as shown. A copy that changed since (another device's edit) keeps its mark. One
    /// call at a time.
    private func removeMark(_ shown: Entry) {
        guard !removingMark else { return }
        removingMark = true
        Task {
            defer { removingMark = false }
            do {
                try await repository.removeConflictMark(shown)
                changed()
            } catch JournalRepositoryError.changedSinceShown {
                markProblem =
                    "This entry changed on another device. Read it again, then remove the mark if you still want to."
            } catch {
                markProblem = "Try again."
            }
        }
    }

    private var markProblemBinding: Binding<Bool> {
        Binding(get: { markProblem != nil }, set: { if !$0 { markProblem = nil } })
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

/// The reading view's content: the collage to the top edge (tap a photo to see it full screen), the journal day and the
/// time it was written, chips (mood, "Imported", the sync badges), the conflict banner of a conflict copy (with
/// `conflictMark`), the not-sent note, the title, the Markdown text, the places (a map card for the first valid place,
/// chips for the rest) and the Apple Journal extras. An entry with no valid place gets a "Places from photos" card once
/// Immich gives its photos' positions. It shows `entry` as given. The reading view (`EntryView`) and the "Suggest
/// moods" reading sheet (`MoodReadingSheet`) both show it.
struct EntryReadingContent: View {
    /// The conflict copy's "Remove the mark", and whether it runs (a second tap does nothing).
    struct ConflictMark {
        let isRemoving: Bool
        let remove: () -> Void
    }

    private struct ViewerTarget: Identifiable {
        let id = UUID()
        let media: [MediaRef]
        let index: Int
    }

    let entry: Entry
    let repository: JournalRepository
    /// The conflict copy's banner; nil shows none (the "Suggest moods" entries are never conflict copies).
    var conflictMark: ConflictMark?
    /// The map card opens the entry map (a page of the timeline); false shows the card with no link (a sheet).
    var opensMap = true

    /// The open journal's photo positions: where the photos of an entry with no valid place were taken.
    @Environment(\.photoPositions) private var positions
    @State private var viewer: ViewerTarget?
    /// The height of the status bar and the glass buttons over the collage.
    @State private var topInset: CGFloat = 0

    var body: some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { topInset = $0 }
            .fullScreenCover(item: $viewer) { target in
                MediaViewer(media: target.media, selection: target.index)
            }
    }

    private var content: some View {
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
                    .frame(height: EntryView.collageHeight)
                }
                article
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
        // No valid place: read where the entry's Immich photos were taken, for the "Places from photos" card.
        .task(id: EntryPhotoRead(entry: entry, store: positions)) {
            guard EntryPhotoRead(entry: entry, store: positions) != nil, let positions else { return }
            await positions.load([entry])
        }
    }

    private var article: some View {
        let badges = SyncNotices.badges(
            for: entry, unsyncedIDs: repository.unsyncedIDs, notSent: SyncNotices(repository: repository).notSent)
        return VStack(alignment: .leading, spacing: 12) {
            let dateLine = EntryView.dateLine(entry)
            if !dateLine.isEmpty {
                Text(dateLine)
                    .font(.footnote.weight(.semibold))
                    .kerning(0.4)
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("entryDateLine")
            }
            // A conflict copy's banner says "Conflict copy": its chip would only repeat it.
            chips(badges: badges.filter { $0 != .conflictCopy })
            if entry.conflictOf != nil, let conflictMark {
                ConflictBanner(
                    otherVersionID: ConflictBanner.otherVersion(of: entry, in: repository.entries)?.id,
                    isRemoving: conflictMark.isRemoving, removeMark: conflictMark.remove)
            }
            if badges.contains(.notSent) {
                Label(EntryView.notSentNote, systemImage: EntryBadge.notSent.systemImage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("notSentNote")
            }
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
            let card = EntryMapCard.card(for: entry, positions: positions?.positions ?? [:])
            if let card {
                mapCard(card)
                    .accessibilityLabel(card.accessibilityLabel)
                    .accessibilityIdentifier(card.identifier)
                    .padding(.top, 6)
            }
            let others = EntryView.otherPlaces(entry.places, card: card)
            if !others.isEmpty {
                otherPlaces(others)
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

    /// The map card: a link to the entry map, or the card alone.
    @ViewBuilder private func mapCard(_ card: EntryMapCard) -> some View {
        if opensMap {
            NavigationLink(value: TimelineRoute.entryMap(entry.id)) {
                MapCardView(card: card)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the places on a map")
        } else {
            MapCardView(card: card, showsChevron: false)
        }
    }

    @ViewBuilder private func chips(badges: [EntryBadge]) -> some View {
        let moods = entry.extras.filter { $0.kind == "mood" }.map(\.text).filter { !$0.isEmpty }
        let imported = EntryCardContent.isImported(entry)
        // "N photos still on iPhone" is on the collage.
        if !moods.isEmpty || imported || !badges.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(moods.enumerated()), id: \.offset) { _, mood in MoodChip(text: mood) }
                    if imported { OutlineChip(text: "Imported") }
                    ForEach(badges, id: \.self) { BadgeChip(badge: $0) }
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
}

/// The reading view's state for an entry that is no longer in the journal (deleted here, or by a sync).
struct EntryDeletedView: View {
    var body: some View {
        ContentUnavailableView(
            "Entry deleted", systemImage: "trash", description: Text("This entry is no longer in your journal."))
    }
}

/// The map card (`EntryMapCard`): a small Apple map at the card's point, the title (the place, or "Places from
/// photos") and the detail (the address, or the number of places).
private struct MapCardView: View {
    let card: EntryMapCard
    /// The chevron of a card that opens the map.
    var showsChevron = true

    var body: some View {
        HStack(spacing: 12) {
            MapTile(point: card.point)
                .frame(width: 72, height: 72)
                .clipShape(.rect(cornerRadius: 20, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(card.title)
                    .font(.callout.weight(.semibold))
                if let detail = card.detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if showsChevron {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, 8)
            }
        }
        .padding(8)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 26, style: .continuous))
        .contentShape(.rect(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .ignore)
    }
}

/// One extra of the entry: from Apple Journal (a workout, activity, music, a contact) or from the "Your day" card
/// (sleep, the stress estimate, the heart line of older entries, movement, a workout, an event). A short text of up to
/// three lines in a small card.
struct ExtraRow: View {
    let extra: Extra

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: Self.systemImage(extra.kind))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
            Text(extra.text)
                .font(.subheadline)
                .lineLimit(3)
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
        case "sleep": "bed.double"
        case "stress": "waveform.path.ecg"
        case "heart": "heart"
        case "steps": "figure.walk"
        case "event": "calendar"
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
        case "sleep": "Sleep"
        case "stress": "Stress"
        case "heart": "Heart"
        case "steps": "Movement"
        case "event": "Event"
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
