import OpenJournalCore
import SwiftUI

/// The entries of one journal day (a calendar tap on a day with two or more entries). Each row opens the reading
/// view. On a crowded day (`HabitStats.crowdedDays`: an entry was probably put on the wrong day), each entry offers
/// "Move to <day>" for each empty day next to it. A move is the same entry with another journal day, after a
/// confirmation.
struct DayEntriesView: View {
    let day: String
    let model: CalendarModel
    /// After a move (the journal syncs it).
    let moved: () -> Void

    private struct MoveTarget: Identifiable {
        let entry: Entry
        let day: CalendarDay
        var id: String { "\(entry.id.uuidString)-\(day.text)" }
    }

    @State private var moveTarget: MoveTarget?
    @State private var problem: String?

    var body: some View {
        let target = CalendarDay(day)
        let stats = model.stats
        let entries = target.map { model.entries(on: $0) } ?? []
        let neighbours = target.map { stats.crowdedDays.contains($0) ? stats.emptyNeighbours(of: $0) : [] } ?? []
        List {
            ForEach(entries, id: \.id) { entry in
                Section {
                    NavigationLink(value: TimelineRoute.entry(entry.id)) {
                        DayEntryRow(entry: entry, today: stats.today.text)
                    }
                    .accessibilityIdentifier("dayEntryRow")
                    ForEach(neighbours, id: \.self) { neighbour in
                        Button {
                            moveTarget = MoveTarget(entry: entry, day: neighbour)
                        } label: {
                            Label(CalendarCopy.moveButton(to: neighbour), systemImage: "arrow.right.circle")
                        }
                        .accessibilityIdentifier("moveEntryButton-\(neighbour.text)")
                    }
                }
            }
        }
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView(
                    "No entries", systemImage: "calendar",
                    description: Text("This day has no entry now."))
            }
        }
        .navigationTitle(EntryDay.longTitle(day))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            moveTarget.map { CalendarCopy.moveQuestion(to: $0.day) } ?? "", isPresented: moveDialogBinding,
            titleVisibility: .visible, presenting: moveTarget
        ) { target in
            Button("Move") { move(target) }
                .accessibilityIdentifier("confirmMoveButton")
            Button("Cancel", role: .cancel) {}
        }
        .alert("Could not move", isPresented: problemBinding, presenting: problem) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in
            Text(problem)
        }
    }

    private func move(_ target: MoveTarget) {
        Task {
            do {
                try await model.move(target.entry, to: target.day)
                moved()
            } catch JournalRepositoryError.changedSinceShown {
                problem = "This entry changed on another device. Look at it again, then move it if you still want to."
            } catch {
                problem = "Try again."
            }
        }
    }

    private var moveDialogBinding: Binding<Bool> {
        Binding(get: { moveTarget != nil }, set: { if !$0 { moveTarget = nil } })
    }

    private var problemBinding: Binding<Bool> {
        Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })
    }
}

/// One entry of the day: its title (or the start of its text), and the time it was written and its place.
struct DayEntryRow: View {
    let entry: Entry
    let today: String

    var body: some View {
        let content = EntryCardContent(entry: entry, today: today)
        VStack(alignment: .leading, spacing: 4) {
            if let title = content.title {
                Text(title)
                    .font(.headline)
                    .lineLimit(2)
            } else if !content.preview.isEmpty {
                Text(MarkdownRendering.attributed(content.preview))
                    .font(.body)
                    .lineLimit(2)
            } else {
                Text("No text")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            let footer = [EntryDay.timeText(of: entry), content.placeName].compactMap { $0 }
            if !footer.isEmpty {
                Text(footer.joined(separator: " · "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}
