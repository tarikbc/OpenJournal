import OpenJournalCore
import SwiftUI

/// The Stats page's heat map: one square per day, weeks as columns (each starting on the iPhone's first weekday), the
/// newest week at the trailing edge, where the map opens. A day with no entry is a quiet square, a day with one entry
/// is the accent at 55 %, and a day with two or more is the accent. The months' names sit above the week of their
/// first day. For VoiceOver the map is one element: "Days with an entry", "300 of 365 days".
struct HeatMapView: View {
    let map: HeatMap

    /// The side of a day: it grows with the text size, up to a limit.
    @ScaledMetric(relativeTo: .caption) private var scaledSide: CGFloat = 13
    /// Room after the newest week, so the name of a month that starts there shows whole.
    @ScaledMetric(relativeTo: .caption2) private var nameRoom: CGFloat = 28

    private static let spacing: CGFloat = 3

    var body: some View {
        let side = min(scaledSide, 28)
        VStack(alignment: .leading, spacing: 12) {
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 4) {
                    monthNames(side: side)
                    HStack(alignment: .top, spacing: Self.spacing) {
                        ForEach(map.weeks.indices, id: \.self) { index in
                            VStack(spacing: Self.spacing) {
                                ForEach(0..<7, id: \.self) { row in
                                    let week = map.weeks[index]
                                    HeatMapCell(cell: row < week.count ? week[row] : nil, side: side)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
                .padding(.trailing, nameRoom)
            }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.trailing)
            HeatMapLegend(side: side)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Days with an entry")
        .accessibilityValue(StatsCopy.dayShare(journaled: map.filledDays, days: map.dayCount))
        .accessibilityIdentifier("statsHeatMap")
    }

    /// "Jan", "Feb" … above the week that holds the month's first day.
    private func monthNames(side: CGFloat) -> some View {
        HStack(spacing: Self.spacing) {
            ForEach(map.weeks.indices, id: \.self) { index in
                let first = map.weeks[index].compactMap { $0 }.first { $0.day.day == 1 }
                Text(first.map { Self.monthName($0.day) } ?? " ")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    // The name may run over the next weeks' columns, which have none.
                    .frame(width: side, alignment: .leading)
            }
        }
    }

    private static func monthName(_ day: CalendarDay) -> String {
        guard let date = EntryDay.date(from: day.text) else { return "" }
        return date.formatted(.dateTime.month(.abbreviated))
    }
}

/// One day of the heat map; nothing for a day outside the map's range.
private struct HeatMapCell: View {
    let cell: HeatCell?
    let side: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: side * 0.25, style: .continuous)
            .fill(HeatMapLegend.fill(count: cell?.count))
            .frame(width: side, height: side)
    }
}

/// "No entry", "1 entry", "2 or more", with their squares.
private struct HeatMapLegend: View {
    let side: CGFloat

    /// The square of a day with `count` entries; clear for a day outside the range (nil).
    static func fill(count: Int?) -> Color {
        switch count {
        case nil: .clear
        case 0?: Color(.tertiarySystemFill)
        case 1?: Color.accentColor.opacity(0.55)
        default: Color.accentColor
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) { items }
            VStack(alignment: .leading, spacing: 6) { items }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var items: some View {
        item("No entry", count: 0)
        item("1 entry", count: 1)
        item("2 or more", count: 2)
    }

    private func item(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: side * 0.25, style: .continuous)
                .fill(Self.fill(count: count))
                .frame(width: side, height: side)
            Text(title)
                .fixedSize()
        }
    }
}
