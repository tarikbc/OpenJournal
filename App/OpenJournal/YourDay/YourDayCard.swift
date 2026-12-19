import OpenJournalCore
import SwiftUI
import UIKit

/// The editor's "Your day" card, under the title and the places: the entry's journal day from Apple Health (sleep,
/// stress, mood, movement, workouts), the calendar (events) and the photos (places), as tiles, and up to three
/// prompts.
///
/// Before "Show my day" it shows its intro and asks nothing; "Not now" turns it off for every entry and the editor
/// drops it (Settings › Journal › Your day turns it on again). A tap on a tile adds it to the entry, a second tap
/// removes it; a workout or an event can also go into the text as a bullet, and a prompt as a line. Nothing is added by
/// itself. The header collapses the card for every entry; collapsed, it reads nothing.
struct YourDayCard: View {
    let model: YourDayModel
    let draft: EditorDraft
    let onPrompt: (String) -> Void
    let onBullet: (String) -> Void
    let onHide: () -> Void

    @Environment(\.openURL) private var openURL

    init(
        model: YourDayModel, draft: EditorDraft, onPrompt: @escaping (String) -> Void,
        onBullet: @escaping (String) -> Void, onHide: @escaping () -> Void
    ) {
        self.model = model
        self.draft = draft
        self.onPrompt = onPrompt
        self.onBullet = onBullet
        self.onHide = onHide
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if model.isExpanded {
                content
            }
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: Self.shape)
        .clipShape(Self.shape)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("yourDayCard")
    }

    private static let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)

    // MARK: Header

    /// Opens or collapses the card; an opened card reads its day.
    private var header: some View {
        Button {
            withAnimation(.snappy) { model.isExpanded.toggle() }
            if model.isExpanded { Task { await model.load() } }
        } label: {
            HStack(spacing: 8) {
                Label {
                    Text("Your day")
                } icon: {
                    Image(systemName: "sparkles")
                        .foregroundStyle(Color.accentColor)
                }
                .font(.headline)
                Spacer(minLength: 8)
                Image(systemName: model.isExpanded ? "chevron.up" : "chevron.down")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Your day")
        .accessibilityValue(model.isExpanded ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("yourDayHeader")
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .intro:
            intro
        case .loading, .ready:
            day
        case .cleared:
            EmptyView()
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(
                "See this day's sleep, heart, mood, movement, events and photo places. Tap one to add it to the entry. "
                    + "Health and calendar data stay on this iPhone."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Show my day") {
                    Task { await model.showMyDay() }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("yourDayShowButton")
                Button("Not now") {
                    model.notNow()
                    onHide()
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("yourDayNotNowButton")
            }
        }
        .padding(.horizontal, 16)
    }

    /// The tiles, the prompts and the notes, as each part of the load ends.
    @ViewBuilder private var day: some View {
        let hasTiles = !model.items.isEmpty || !model.places.isEmpty
        let prompts = Self.shownPrompts(model.prompts, text: draft.text)
        if model.phase == .loading, !hasTiles, model.prompts.isEmpty, model.notes.isEmpty {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Reading your day…")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .accessibilityElement(children: .combine)
        }
        if hasTiles {
            tiles
        }
        if !prompts.isEmpty {
            promptRow(prompts)
        }
        notes
        if model.phase == .ready, !hasTiles, model.notes.isEmpty {
            Text("Nothing recorded for this day.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
        }
    }

    // MARK: Tiles

    private var tiles: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(model.items) { item in
                    itemTile(item)
                }
                ForEach(Array(model.places.enumerated()), id: \.element.id) { index, place in
                    placeTile(place, index: index)
                }
            }
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }

    /// A tap adds the item or removes it. An item without an extra (a stress estimate without a level) cannot be
    /// added: it has no add mark, and a tap does nothing.
    private func itemTile(_ item: DayItem) -> some View {
        let canAdd = item.extra != nil
        let isAdded = draft.isAdded(item)
        return Button {
            if canAdd { draft.toggle(item) }
        } label: {
            DayTile(
                title: item.title, detail: item.detail,
                systemImage: ExtraRow.systemImage(item.extra?.kind ?? item.kind.rawValue), isAdded: isAdded,
                canAdd: canAdd)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.accessibilityText)
        .accessibilityValue(canAdd ? Self.addedValue(isAdded) : "")
        .accessibilityHint(canAdd ? Self.addedHint(isAdded) : "")
        .accessibilityIdentifier("yourDayItem-\(item.id)")
        .modifier(BulletActions(bullet: item.bullet, id: item.id, add: onBullet))
    }

    private func placeTile(_ place: PhotoPlace, index: Int) -> some View {
        let isAdded = draft.hasPlace(place)
        return Button {
            draft.togglePlace(place)
        } label: {
            DayTile(
                title: place.place.name, detail: "From photos", systemImage: "mappin.and.ellipse", isAdded: isAdded)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Place: \(place.place.name), from photos")
        .accessibilityValue(Self.addedValue(isAdded))
        .accessibilityHint(Self.addedHint(isAdded))
        .accessibilityIdentifier("yourDayPlace-\(index)")
    }

    private static func addedValue(_ isAdded: Bool) -> String {
        isAdded ? "Added" : "Not added"
    }

    private static func addedHint(_ isAdded: Bool) -> String {
        isAdded ? "Removes it from the entry" : "Adds it to the entry"
    }

    // MARK: Prompts

    private func promptRow(_ prompts: [(offset: Int, element: String)]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(prompts, id: \.offset) { index, prompt in
                    Button {
                        onPrompt(prompt)
                    } label: {
                        WidthRange(max: 260) {
                            Label {
                                Text(prompt)
                                    .lineLimit(3)
                                    .multilineTextAlignment(.leading)
                            } icon: {
                                Image(systemName: "text.bubble")
                                    .foregroundStyle(Color.accentColor)
                            }
                            .font(.subheadline)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                        }
                        .background(Color(.tertiarySystemBackground), in: .rect(cornerRadius: 20, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(prompt)
                    .accessibilityHint("Adds the question to the text")
                    .accessibilityIdentifier("yourDayPrompt-\(index)")
                }
            }
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
    }

    /// The prompts with their position, without those that already are a whole line of the text (as a bullet or with
    /// bold and italic too): a tapped prompt leaves the row.
    static func shownPrompts(_ prompts: [String], text: String) -> [(offset: Int, element: String)] {
        let lines = Set(RichMarkdown.lines(from: text).map { $0.text.trimmingCharacters(in: .whitespaces) })
        return prompts.enumerated().filter { !lines.contains(DayText.oneLine($0.element)) }
    }

    // MARK: Notes

    /// A note line for each part the card cannot read, each with "Open Settings" (Health hides a read denial, so a
    /// day with no Health data also offers the way to its access).
    @ViewBuilder private var notes: some View {
        if model.notes.contains(.calendarOff) {
            noteLine("Calendar access is off.", id: "yourDayCalendarOff", settingsID: "yourDayOpenSettings")
        }
        if model.notes.contains(.noHealthData) {
            noteLine("No Health data for this day.", id: "yourDayNoHealth", settingsID: "yourDayHealthSettings")
        }
    }

    private func noteLine(_ text: String, id: String, settingsID: String) -> some View {
        HStack(spacing: 8) {
            Text(text)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(id)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            .accessibilityIdentifier(settingsID)
        }
        .font(.footnote)
        .padding(.horizontal, 16)
    }
}

/// A tile of the card: the kind's icon and the add mark (a check when added; none when it cannot be added), then the
/// title (one line) and the detail (up to two lines, so the trend words show; none when empty). The widest tile grows
/// with the text size.
private struct DayTile: View {
    let title: String
    let detail: String
    let systemImage: String
    let isAdded: Bool
    var canAdd = true

    @ScaledMetric(relativeTo: .subheadline) private var maxWidth: CGFloat = 220

    private static let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        WidthRange(min: 120, max: maxWidth) {
            face
                .padding(12)
        }
        .background(Color(.tertiarySystemBackground), in: Self.shape)
        .overlay {
            Self.shape.strokeBorder(isAdded ? Color.accentColor : Color.clear, lineWidth: 1.5)
        }
        .contentShape(Self.shape)
    }

    private var face: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer(minLength: 12)
                if canAdd {
                    Image(systemName: isAdded ? "checkmark.circle.fill" : "plus.circle")
                        .font(.title3)
                        .foregroundStyle(isAdded ? Color.accentColor : Color.secondary)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .padding(.bottom, 6)
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// "Add as a bullet" for a workout or an event (a tile with a bullet text): in the tile's context menu and as an
/// accessibility action.
private struct BulletActions: ViewModifier {
    let bullet: String?
    let id: String
    let add: (String) -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if let bullet {
            content
                .contextMenu {
                    Button {
                        add(bullet)
                    } label: {
                        Label("Add as a bullet", systemImage: "list.bullet")
                    }
                    .accessibilityIdentifier("yourDayBullet-\(id)")
                }
                .accessibilityAction(named: "Add as a bullet") { add(bullet) }
        } else {
            content
        }
    }
}

/// Its content at its own width, kept between `min` and `max`: in a horizontal scroll view (which offers any width)
/// a longer text wraps or is cut instead of growing the row. (A flexible frame would let the text run past its edge.)
private struct WidthRange: Layout {
    var min: CGFloat = 0
    let max: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let ideal = content.sizeThatFits(.unspecified).width
        let width = Swift.min(Swift.max(ideal, min), max)
        return content.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}
