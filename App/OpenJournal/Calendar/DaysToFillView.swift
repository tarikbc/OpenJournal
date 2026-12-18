import OpenJournalCore
import SwiftUI

/// The empty days from the habit start to yesterday, newest first (the calendar's "Days to fill"). A tap starts a new
/// entry on that day. A day next to a crowded day (two or more entries) links to that day's entries: one of them may
/// belong here.
struct DaysToFillView: View {
    let model: CalendarModel
    /// Starts a new entry on the day (`AppModel.open(day:)`).
    let open: (String) -> Void
    /// Shows the entries of a crowded day.
    let showDay: (String) -> Void

    var body: some View {
        let stats = model.stats
        List(stats.daysToFill, id: \.self) { day in
            VStack(alignment: .leading, spacing: 6) {
                Button { open(day.text) } label: {
                    HStack {
                        Text(EntryDay.longTitle(day.text))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        Image(systemName: "square.and.pencil")
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                // Plain: the date stays in the text color, and the link under it is its own button.
                .buttonStyle(.plain)
                .accessibilityHint("Starts an entry on this day")
                .accessibilityIdentifier("dayToFill-\(day.text)")
                ForEach(crowdedNeighbours(of: day, stats: stats), id: \.self) { crowded in
                    Button {
                        showDay(crowded.text)
                    } label: {
                        Label(
                            CalendarCopy.crowdedLink(crowded, count: stats.counts[crowded] ?? 0),
                            systemImage: "arrow.turn.down.right")
                            .font(.subheadline)
                    }
                    .buttonStyle(.borderless)
                    .tint(.orange)
                    .accessibilityIdentifier("crowdedDayLink-\(crowded.text)")
                }
            }
            .padding(.vertical, 2)
        }
        .overlay {
            if stats.daysToFill.isEmpty {
                ContentUnavailableView {
                    Label("No days to fill", systemImage: "checkmark.circle")
                } description: {
                    if let start = stats.start { Text(CalendarCopy.allFilled(since: start)) }
                }
            }
        }
        .navigationTitle("Days to fill")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The crowded days next to `day`, oldest first.
    private func crowdedNeighbours(of day: CalendarDay, stats: HabitStats) -> [CalendarDay] {
        [day.adding(days: -1), day.adding(days: 1)].filter { stats.crowdedDays.contains($0) }
    }
}
