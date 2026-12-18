import OpenJournalCore
import SwiftUI

/// What a timeline card shows for one entry. Pure: made from the entry and today's journal day only.
struct EntryCardContent: Equatable {
    let id: UUID
    /// The title, if the entry has one.
    let title: String?
    /// The start of the text (a few lines), as written; the card draws it as Markdown.
    let preview: String
    /// "Today", "Yesterday", "Sunday", "16 December" (the journal day, never the moment it was written).
    let dayText: String
    /// The first place's name.
    let placeName: String?
    let layout: CollageLayout
    /// Photos still only on this iPhone (pending links).
    let pendingCount: Int
    /// The state of mind from Apple Journal ("Calm"), if any.
    let mood: String?
    /// Imported from Apple Journal (plan 3b).
    let isImported: Bool
    /// The title is the day's default title (`EntryDay.isDateTitle`): the footer leaves out the day.
    let titleIsDate: Bool

    init(entry: Entry, today: String, locale: Locale = .current) {
        id = entry.id
        let title = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.title = title.isEmpty ? nil : title
        preview = Self.preview(entry.body)
        dayText = EntryDay.relativeTitle(entry.day, today: today)
        placeName = entry.places.first?.name
        layout = CollageLayout.make(mediaCount: entry.media.count, hasPlace: !entry.places.isEmpty)
        pendingCount = Self.pendingCount(entry.media)
        mood = Self.mood(entry.extras)
        isImported = Self.isImported(entry)
        titleIsDate = EntryDay.isDateTitle(entry.title, of: entry.day, locale: locale)
    }

    /// "Today · Pinheiros market". Without the day when the title is the day's default title (it says the date): only
    /// the place, or nothing.
    var footer: String {
        [titleIsDate ? nil : dayText, placeName].compactMap { $0 }.joined(separator: " · ")
    }

    static let previewLines = 6
    static let previewCharacters = 400

    /// The first lines of the text that have words, at most `previewLines` lines and about `previewCharacters`
    /// characters. Only this part is drawn, so a long entry costs no more than a short one.
    static func preview(_ body: String) -> String {
        var lines: [Substring] = []
        var count = 0
        for line in body.split(separator: "\n", omittingEmptySubsequences: true) {
            guard !line.allSatisfy(\.isWhitespace) else { continue }
            if count + line.count > previewCharacters {
                if lines.isEmpty { lines.append(line.prefix(previewCharacters)) }
                break
            }
            lines.append(line)
            count += line.count + 1
            if lines.count == previewLines { break }
        }
        return lines.joined(separator: "\n")
    }

    static func pendingCount(_ media: [MediaRef]) -> Int {
        media.filter { if case .pending = $0.link { true } else { false } }.count
    }

    /// "1 photo still on iPhone", "3 photos still on iPhone".
    static func pendingText(_ count: Int) -> String {
        count == 1 ? "1 photo still on iPhone" : "\(count) photos still on iPhone"
    }

    /// The labels of the first state of mind ("Calm, Content" of "Calm, Content · Family").
    static func mood(_ extras: [Extra]) -> String? {
        guard let text = extras.first(where: { $0.kind == "mood" })?.text else { return nil }
        let labels = text.components(separatedBy: " · ").first?.trimmingCharacters(in: .whitespaces) ?? ""
        return labels.isEmpty ? nil : labels
    }

    static func isImported(_ entry: Entry) -> Bool {
        entry.source?.hasPrefix("apple-journal:") ?? false
    }
}

/// One timeline card (screen 1): the collage, chips (mood, "Imported", the sync badges), the title, a few lines of
/// text, the day and place (no day under a title that is the day's default), and an actions button. The card opens the
/// reading view; Edit and Delete are in its menu.
struct EntryCard: View {
    let entry: Entry
    let content: EntryCardContent
    /// "Conflict copy", "Not sent", "Not synced" (`SyncNotices.badges(for:unsyncedIDs:notSent:)`).
    let badges: [EntryBadge]
    let edit: () -> Void
    let delete: () -> Void

    static let collageHeight: CGFloat = 186
    static let mapOnlyHeight: CGFloat = 118
    static let cornerRadius: CGFloat = 30

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            NavigationLink(value: TimelineRoute.entry(entry.id)) { label }
                .buttonStyle(.plain)
                .accessibilityIdentifier("entryCard")
            actions
        }
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: Self.cornerRadius))
        .contentShape(.rect(cornerRadius: Self.cornerRadius))
    }

    private var label: some View {
        VStack(alignment: .leading, spacing: 0) {
            if content.layout.shape != .none {
                CollageView(media: entry.media, place: entry.places.first, layout: content.layout, style: .card)
                    .frame(height: collageHeight)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(collageLabel)
            }
            VStack(alignment: .leading, spacing: 6) {
                chips
                if let title = content.title {
                    Text(title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
                if !content.preview.isEmpty {
                    Text(MarkdownRendering.attributed(content.preview))
                        .font(content.title == nil ? .body : .subheadline)
                        .foregroundStyle(content.title == nil ? .primary : .secondary)
                        .lineLimit(3)
                }
                if content.footer.isEmpty {
                    // The actions button's line.
                    Color.clear
                        .frame(height: 32)
                } else {
                    Label {
                        Text(content.footer)
                    } icon: {
                        Image(systemName: content.placeName == nil ? "calendar" : "mappin.and.ellipse")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    // Room for the actions button on the same line.
                    .padding(.trailing, 44)
                    .frame(minHeight: 32, alignment: .leading)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect(cornerRadius: Self.cornerRadius))
    }

    private var collageHeight: CGFloat {
        content.layout.cells == [.map] ? Self.mapOnlyHeight : Self.collageHeight
    }

    private var collageLabel: String {
        var parts = [EditorView.summary(media: entry.media, places: [])].filter { !$0.isEmpty }
        if content.pendingCount > 0 { parts.append(EntryCardContent.pendingText(content.pendingCount)) }
        if parts.isEmpty, let place = content.placeName { parts.append("Map of \(place)") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder private var chips: some View {
        if content.mood != nil || content.isImported || !badges.isEmpty {
            HStack(spacing: 6) {
                if let mood = content.mood { MoodChip(text: mood) }
                if content.isImported { OutlineChip(text: "Imported") }
                ForEach(badges, id: \.self) { BadgeChip(badge: $0) }
            }
            .padding(.bottom, 2)
        }
    }

    private var actions: some View {
        Menu {
            Button(action: edit) { Label("Edit", systemImage: "pencil") }
            Button(role: .destructive, action: delete) { Label("Delete", systemImage: "trash") }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .tint(.secondary)
        .accessibilityLabel("Entry actions")
        .accessibilityIdentifier("entryActionsButton")
        .padding(.trailing, 8)
        .padding(.bottom, 2)
    }
}

/// The state of mind from Apple Journal, as a filled chip.
struct MoodChip: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "face.smiling")
            .labelStyle(ChipLabelStyle())
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.14), in: .capsule)
            .accessibilityLabel("Mood: \(text)")
    }
}

/// A sync badge: "Conflict copy" stands out (a copy to merge by hand); "Not sent" and "Not synced" are quiet.
struct BadgeChip: View {
    let badge: EntryBadge

    var body: some View {
        if badge == .conflictCopy {
            Label(badge.rawValue, systemImage: badge.systemImage)
                .labelStyle(ChipLabelStyle())
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.18), in: .capsule)
        } else {
            OutlineChip(text: badge.rawValue, systemImage: badge.systemImage)
        }
    }
}

/// A quiet outlined chip ("Imported", "Not synced").
struct OutlineChip: View {
    let text: String
    var systemImage: String?

    var body: some View {
        Group {
            if let systemImage {
                Label(text, systemImage: systemImage).labelStyle(ChipLabelStyle())
            } else {
                Text(text)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .overlay(Capsule().strokeBorder(Color(.separator), lineWidth: 1))
    }
}

/// A small icon before the chip's text.
private struct ChipLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
        .lineLimit(1)
    }
}
