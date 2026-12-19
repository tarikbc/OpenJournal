import OpenJournalCore
import SwiftUI

/// The calendar (from the timeline's Calendar button): the current and longest streaks, the days to fill, and a month
/// grid of journal days from today's month back to the month of the habit start (or of the first entry). Like the
/// timeline, the newest month comes first, so the calendar opens on the current month with no scrolling.
///
/// A filled day is a disc in the accent color (with the count when it has two or more entries); a day to fill has a
/// ring; today has an accent ring until it has an entry. A tap opens the day (`CalendarModel.route(for:)`). The Stats
/// button in the top bar opens the Stats page.
///
/// On a Sunday (today's journal day) the "Week in review" card shows above the months; its button opens the review
/// entry (`JournalRoute.review(day:)`).
struct CalendarView: View {
    let model: CalendarModel
    /// The "Week in review" card's model (made by the app at unlock); nil: no card. Read through the closure, so a model
    /// that the app makes again (a new journal day, another "Your day" choice) reaches the page that shows.
    var review: () -> WeekReviewModel? = { nil }
    /// Opens a tapped day, or the review entry.
    let open: (JournalRoute) -> Void
    let showDaysToFill: () -> Void

    var body: some View {
        // One computation per update: the grid and the header read the same stats.
        let stats = model.stats
        let months = CalendarModel.months(for: stats, firstWeekday: model.firstWeekday).reversed()
        let review = self.review()
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 28) {
                if let review, let facts = review.facts, WeekReview.isReviewDay(model.today.text),
                    review.today == model.today.text
                {
                    WeekReviewCard(
                        facts: facts, sleepAverage: review.sleepAverage, healthWorkouts: review.healthWorkouts
                    ) {
                        open(.review(day: facts.end))
                    }
                }
                ForEach(months) { month in
                    CalendarMonthView(month: month, stats: stats) { day in
                        if let route = model.route(for: day) { open(route) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .accessibilityIdentifier("calendarGrid")
        .safeAreaBar(edge: .top) {
            VStack(spacing: 12) {
                CalendarStatsHeader(stats: stats, showDaysToFill: showDaysToFill)
                CalendarWeekdayRow(firstWeekday: model.firstWeekday)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Calendar")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: TimelineRoute.stats) { Image(systemName: "chart.bar.xaxis") }
                    .accessibilityLabel("Stats")
                    .accessibilityIdentifier("statsButton")
            }
        }
        .onAppear { model.refreshToday() }
        // The card's facts and Health values: read when the page shows, and for each new model (a new journal day).
        .task(id: review.map(ObjectIdentifier.init)) { await review?.load() }
    }
}

/// "Current streak", "Longest streak" and "Days to fill" (a button to the list of those days).
struct CalendarStatsHeader: View {
    let stats: HabitStats
    let showDaysToFill: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            // Tiles of one height: each fills the row, and the row is as tall as its tallest tile.
            HStack(alignment: .top, spacing: 10) { tiles(compact: false) }
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 8) { tiles(compact: true) }
        }
    }

    @ViewBuilder private func tiles(compact: Bool) -> some View {
        StatTile(title: "Current streak", value: CalendarCopy.days(stats.currentStreak), compact: compact)
            .accessibilityIdentifier("currentStreak")
        StatTile(title: "Longest streak", value: CalendarCopy.days(stats.longestStreak), compact: compact)
            .accessibilityIdentifier("longestStreak")
        Button(action: showDaysToFill) {
            StatTile(
                title: "Days to fill", value: "\(stats.daysToFill.count)",
                detail: stats.start.map { CalendarCopy.since($0) }, isLink: true,
                isAlert: !stats.daysToFill.isEmpty, compact: compact)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("daysToFillButton")
    }
}

/// One number of the calendar's header and of the Stats page.
struct StatTile: View {
    let title: String
    let value: String
    var detail: String?
    var isLink = false
    var isAlert = false
    let compact: Bool

    var body: some View {
        Group {
            if compact {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.subheadline).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 2) {
                        valueText
                        detailText
                    }
                    chevron
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(title).font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        chevron
                    }
                    valueText
                    detailText
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxHeight: compact ? nil : .infinity, alignment: .top)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
        .contentShape(.rect(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isLink ? .isButton : [])
    }

    private var valueText: some View {
        Text(value)
            .font(.title3.weight(.bold).monospacedDigit())
            .foregroundStyle(isAlert ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }

    @ViewBuilder private var detailText: some View {
        if let detail {
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    @ViewBuilder private var chevron: some View {
        if isLink {
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
    }
}

/// The weekday letters over the grid, from the iPhone's first weekday.
struct CalendarWeekdayRow: View {
    let firstWeekday: Int

    var body: some View {
        let symbols = Calendar.current.veryShortStandaloneWeekdaySymbols
        HStack(spacing: 4) {
            ForEach(0..<7, id: \.self) { column in
                Text(symbols[(firstWeekday - 1 + column) % 7])
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
        .accessibilityHidden(true)
    }
}

/// One month: its title and a 7-column grid of days.
struct CalendarMonthView: View {
    let month: MonthGrid
    let stats: HabitStats
    let tap: (CalendarDay) -> Void

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(Timeline.monthTitle(month.id))
                .font(.title3.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: Self.columns, spacing: 6) {
                ForEach(Array(month.cells.enumerated()), id: \.offset) { _, cell in
                    if let day = cell {
                        CalendarDayCell(
                            day: day, state: stats.state(of: day), today: stats.today,
                            isCrowded: stats.crowdedDays.contains(day)
                        ) {
                            tap(day)
                        }
                    } else {
                        Color.clear
                            .frame(height: 1)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }
}

/// One day of the grid.
struct CalendarDayCell: View {
    let day: CalendarDay
    let state: DayState
    let today: CalendarDay
    /// Two or more entries next to an empty day: the count shows in orange.
    let isCrowded: Bool
    let tap: () -> Void

    private var isToday: Bool { day == today }

    private var count: Int {
        if case .filled(let count) = state { return count }
        return 0
    }

    var body: some View {
        Button(action: tap) {
            // A square as wide as the column.
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    ZStack {
                        mark
                        Text("\(day.day)")
                            .font(.callout.weight(isToday ? .bold : .regular).monospacedDigit())
                            .foregroundStyle(numberStyle)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                    }
                    .padding(3)
                }
                .overlay(alignment: .topTrailing) { countBadge }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(state == .future)
        .accessibilityLabel(CalendarCopy.dayLabel(day, today: today))
        .accessibilityValue(CalendarCopy.entryCount(count))
        .accessibilityIdentifier("calendarDay-\(day.text)")
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case .filled:
            Circle().fill(.tint)
        case .toFill:
            Circle().strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1.5)
        case .open:
            Circle().strokeBorder(.tint, lineWidth: 2)
        case .beforeStart, .future:
            EmptyView()
        }
    }

    private var numberStyle: AnyShapeStyle {
        switch state {
        case .filled: AnyShapeStyle(.white)
        case .open: AnyShapeStyle(.tint)
        case .toFill: AnyShapeStyle(.primary)
        case .beforeStart, .future: AnyShapeStyle(.secondary)
        }
    }

    @ViewBuilder private var countBadge: some View {
        if count >= 2 {
            Text("\(count)")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .frame(minWidth: 16, minHeight: 16)
                .background(isCrowded ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint), in: .capsule)
                .overlay(Capsule().strokeBorder(Color(.systemGroupedBackground), lineWidth: 1.5))
                .accessibilityHidden(true)
        }
    }
}
