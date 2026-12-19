import OpenJournalCore
import SwiftUI

/// The Stats page (G4), from the calendar's Stats button: the journal's numbers in sections, counted when the page
/// opens (`StatsModel.refresh()`), in memory only.
///
/// While the first count runs, the page says so; with no counted entry it says how to start. Rows open an entry or the
/// Places page on a place, on the timeline's navigation stack. The lock closes the page with the timeline.
struct StatsView: View {
    let model: StatsModel
    /// 1 = Sunday … 7 = Saturday: the heat map's weeks and the weekday chart start on it.
    let firstWeekday: Int
    /// The Moods section offers "Suggest moods" (the app has a mood model).
    var canSuggestMoods = false

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Stats")
            .navigationBarTitleDisplayMode(.inline)
            .accessibilityIdentifier("statsPage")
            .task { await model.refresh() }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .idle, .counting:
            ProgressView("Counting…")
        case .ready(let stats):
            if stats.content.entryCount == 0 {
                ContentUnavailableView(
                    "No entries yet", systemImage: "chart.bar",
                    description: Text("Stats show after your first entry."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 32) {
                        StatsSummarySection(stats: stats)
                        StatsConsistencySection(stats: stats, firstWeekday: firstWeekday)
                        StatsWeekdaysSection(consistency: stats.consistency, firstWeekday: firstWeekday)
                        StatsWritingTimeSection(content: stats.content)
                        StatsWordsSection(content: stats.content, today: stats.today, model: model)
                        StatsPlacesSection(places: stats.content.topPlaces)
                        // With no moods yet, the section shows only "Suggest moods" (when the app can suggest).
                        if !stats.content.topMoods.isEmpty || canSuggestMoods {
                            StatsMoodsSection(content: stats.content, canSuggestMoods: canSuggestMoods)
                        }
                        StatsPhotosSection(content: stats.content)
                        StatsOnThisDaySection(past: stats.content.onThisDay, today: stats.today, model: model)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 32)
                }
            }
        }
    }
}

// MARK: Shared parts

/// One section of the Stats page: a header, its cards, and maybe a footer.
struct StatsSection<Content: View>: View {
    let title: String
    let identifier: String
    let footer: String?
    let content: Content

    init(_ title: String, id identifier: String, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.identifier = identifier
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            content
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

/// A card of a section: rows, a chart, or a note.
struct StatsCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20, style: .continuous))
    }
}

/// A quiet line in a card when a section has nothing to show ("No places yet.").
struct StatsNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.body)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One number of a tile grid.
struct StatsTileValue: Identifiable {
    let title: String
    let value: String
    var id: String { title }
}

/// `StatTile`s in rows (a row of one spans the width). At the largest text sizes, one compact tile per line.
struct StatsTileGrid: View {
    let rows: [[StatsTileValue]]

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(spacing: 8) {
                ForEach(rows.flatMap { $0 }) { tile in
                    StatTile(title: tile.title, value: tile.value, compact: true)
                }
            }
        } else {
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    GridRow {
                        ForEach(row) { tile in
                            StatTile(title: tile.title, value: tile.value, compact: false)
                                .gridCellColumns(row.count == 1 ? 2 : 1)
                        }
                    }
                }
            }
            // Tiles of one height per row: each fills its cell, and the row is as tall as its tallest tile.
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A row with a title and a value on the right; at the largest text sizes the value goes under the title.
struct StatsValueRow: View {
    let title: String
    let value: String

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
        layout {
            Text(title)
                .foregroundStyle(.primary)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
            Text(value)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// A chevron at the end of a row that opens a page.
struct StatsChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }
}
