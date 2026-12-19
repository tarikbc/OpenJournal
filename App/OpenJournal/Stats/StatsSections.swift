import Charts
import OpenJournalCore
import SwiftUI

// The sections of the Stats page, in the page's order. Each reads only the numbers it shows. Charts use the accent
// color, `Date` x values for months (the month's first day at noon), and follow light and dark and the text size.

// MARK: 1. Summary

struct StatsSummarySection: View {
    let stats: JournalStats

    var body: some View {
        let first = stats.consistency.firstDay.map { EntryDay.dateTitle($0.text, style: .abbreviated) } ?? "–"
        StatsSection("Summary", id: "statsSummary") {
            StatsTileGrid(rows: [
                [
                    StatsTileValue(title: "Entries", value: stats.content.entryCount.formatted()),
                    StatsTileValue(title: "Journaled days", value: stats.consistency.journaledDays.formatted()),
                ],
                [StatsTileValue(title: "First entry", value: first)],
                [
                    StatsTileValue(title: "Current streak", value: CalendarCopy.days(stats.habit.currentStreak)),
                    StatsTileValue(title: "Longest streak", value: CalendarCopy.days(stats.habit.longestStreak)),
                ],
            ])
        }
    }
}

// MARK: 2. Consistency

/// The heat map (the last 12 months, or a year), the share of journaled days per month and per year, counted from the
/// habit start.
struct StatsConsistencySection: View {
    let stats: JournalStats
    let firstWeekday: Int

    /// The heat map's year; nil: the last 12 months.
    @State private var year: Int?

    var body: some View {
        let consistency = stats.consistency
        StatsSection(
            "Consistency", id: "statsConsistency", footer: consistency.start.map { StatsCopy.countedFrom($0) }
        ) {
            StatsCard {
                Picker("Year", selection: $year) {
                    Text("Last 12 months").tag(Int?.none)
                    ForEach(consistency.entryYears, id: \.self) { year in
                        Text(String(year)).tag(Int?.some(year))
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("statsYearPicker")
                // A new year opens at its newest week again.
                HeatMapView(map: stats.heatMap(year: year, firstWeekday: firstWeekday))
                    .id(year)
            }
            if !consistency.months.isEmpty {
                StatsCard {
                    StatsChartTitle("Days with an entry, by month")
                    StatsMonthShareChart(months: consistency.months)
                }
                StatsCard {
                    ForEach(Array(consistency.years.reversed().enumerated()), id: \.element.year) { index, share in
                        if index > 0 { Divider() }
                        StatsYearRow(share: share)
                    }
                }
            }
        }
    }
}

/// "2026", "86%" and "13 of 15 days".
private struct StatsYearRow: View {
    let share: YearShare

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(String(share.year))
                .font(.headline.monospacedDigit())
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                Text(StatsCopy.percent(share.share))
                    .font(.headline.monospacedDigit())
                Text(StatsCopy.dayShare(journaled: share.journaled, days: share.days))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("statsYearRow-\(share.year)")
    }
}

/// The share of journaled days per month, 0–100 %.
private struct StatsMonthShareChart: View {
    let months: [MonthShare]

    var body: some View {
        Chart(months, id: \.month) { share in
            BarMark(
                x: .value("Month", StatsChart.date(share.month), unit: .month),
                y: .value("Days with an entry", share.share * 100), width: StatsChart.monthBarWidth(months.count))
                .foregroundStyle(StatsChart.accent)
                .accessibilityLabel(StatsChart.monthTitle(share.month))
                .accessibilityValue(
                    "\(StatsCopy.percent(share.share)), "
                        + StatsCopy.dayShare(journaled: share.journaled, days: share.days))
        }
        .chartYScale(domain: 0...100)
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, 50, 100]) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let percent = value.as(Double.self) { Text(StatsCopy.percent(percent / 100)) }
                }
            }
        }
        .monthAxis(months.map(\.month))
        .statsChart(identifier: "statsMonthChart")
    }
}

// MARK: 3. Weekdays

/// The share of journaled days per weekday, in the iPhone's week order, with the strongest and the weakest day.
struct StatsWeekdaysSection: View {
    let consistency: ConsistencyStats
    let firstWeekday: Int

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let order = StatsChart.weekdays(from: firstWeekday)
        // The bars are keyed by the weekday's name; the axis shows a short one ("Sun", or "S" at the largest sizes).
        let marks = Dictionary(
            order.map { (StatsCopy.weekdayName($0), StatsChart.weekdayMark($0, narrow: typeSize.isAccessibilitySize)) },
            uniquingKeysWith: { first, _ in first })
        StatsSection("Weekdays", id: "statsWeekdays") {
            StatsCard {
                StatsChartTitle("Days with an entry, by weekday")
                Chart(order, id: \.self) { weekday in
                    let share = consistency.weekdays.first { $0.weekday == weekday }
                    BarMark(
                        x: .value("Weekday", StatsCopy.weekdayName(weekday)),
                        y: .value("Days with an entry", (share?.share ?? 0) * 100))
                        .foregroundStyle(StatsChart.accent)
                        .accessibilityLabel(StatsCopy.weekdayName(weekday))
                        .accessibilityValue(StatsCopy.percent(share?.share ?? 0))
                }
                .chartXScale(domain: order.map { StatsCopy.weekdayName($0) })
                .chartXAxis {
                    AxisMarks { value in
                        AxisValueLabel {
                            if let name = value.as(String.self) { Text(marks[name] ?? name) }
                        }
                    }
                }
                .chartYScale(domain: 0...100)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, 50, 100]) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let percent = value.as(Double.self) { Text(StatsCopy.percent(percent / 100)) }
                        }
                    }
                }
                .statsChart(identifier: "statsWeekdayChart")
                if let strongest = consistency.strongestWeekday {
                    Divider()
                    StatsValueRow(title: "Strongest day", value: line(strongest))
                }
                if let weakest = consistency.weakestWeekday {
                    Divider()
                    StatsValueRow(title: "Weakest day", value: line(weakest))
                }
            }
        }
    }

    /// "Sunday · 86%".
    private func line(_ weekday: Int) -> String {
        let share = consistency.weekdays.first { $0.weekday == weekday }?.share ?? 0
        return "\(StatsCopy.weekdayName(weekday)) · \(StatsCopy.percent(share))"
    }
}

// MARK: 4. Writing time

/// Entries per hour of the day, from the entries written in OpenJournal; a note until there are enough.
struct StatsWritingTimeSection: View {
    let content: ContentStats

    var body: some View {
        StatsSection(
            "Writing time", id: "statsWritingTime",
            footer: content.usualHour == nil
                ? nil : "Only entries written in OpenJournal. Imported entries have no real writing time."
        ) {
            StatsCard {
                if let hour = content.usualHour {
                    Text(StatsCopy.usualHour(hour))
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    StatsWritingTimeChart(hours: content.writingHours)
                } else {
                    StatsNote(text: StatsCopy.writingTimeMissing)
                        .accessibilityIdentifier("statsWritingTimeNote")
                }
            }
        }
    }
}

/// `writingHours` from 5 a.m. through 4 a.m. (`ContentStats.hourOrder`).
private struct StatsWritingTimeChart: View {
    let hours: [Int]

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let order = ContentStats.hourOrder
        let labeled = Set(
            stride(from: 0, to: order.count, by: typeSize.isAccessibilitySize ? 6 : 3).map {
                StatsCopy.hourMark(order[$0])
            })
        Chart(order, id: \.self) { hour in
            let count = hours.indices.contains(hour) ? hours[hour] : 0
            BarMark(x: .value("Hour", StatsCopy.hourMark(hour)), y: .value("Entries", count))
                .foregroundStyle(StatsChart.accent)
                .accessibilityLabel(StatsCopy.hourText(hour))
                .accessibilityValue(CalendarCopy.entryCount(count))
        }
        .chartXScale(domain: order.map { StatsCopy.hourMark($0) })
        .chartXAxis {
            AxisMarks { value in
                if let hour = value.as(String.self), labeled.contains(hour) {
                    AxisValueLabel()
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3))
        }
        .statsChart(identifier: "statsWritingTimeChart")
    }
}

// MARK: 5. Words

/// The words of the bodies: the total, the average per entry, the longest entry (it opens), and words per month.
struct StatsWordsSection: View {
    let content: ContentStats
    let today: CalendarDay
    let model: StatsModel

    var body: some View {
        StatsSection("Words", id: "statsWords") {
            StatsTileGrid(rows: [
                [
                    StatsTileValue(title: "Words", value: content.totalWords.formatted()),
                    StatsTileValue(title: "Average per entry", value: content.averageWords.formatted()),
                ]
            ])
            if let longest = content.longest, let entry = model.entry(longest.id) {
                NavigationLink(value: TimelineRoute.entry(longest.id)) {
                    StatsCard {
                        Text("Longest entry")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        HStack(alignment: .center, spacing: 8) {
                            StatsEntryRow(
                                entry: entry, today: today,
                                footer: EntryListRow.footer(
                                    day: entry.day, title: entry.title, rest: [StatsCopy.words(longest.words)]))
                            StatsChevron()
                        }
                    }
                    .contentShape(.rect(cornerRadius: 20))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("statsLongestEntry")
            }
            if content.wordsPerMonth.contains(where: { $0.count > 0 }) {
                StatsCard {
                    StatsChartTitle("Words by month")
                    Chart(content.wordsPerMonth, id: \.month) { month in
                        BarMark(
                            x: .value("Month", StatsChart.date(month.month), unit: .month),
                            y: .value("Words", month.count),
                            width: StatsChart.monthBarWidth(content.wordsPerMonth.count))
                            .foregroundStyle(StatsChart.accent)
                            .accessibilityLabel(StatsChart.monthTitle(month.month))
                            .accessibilityValue(StatsCopy.words(month.count))
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading, values: .automatic(desiredCount: 3))
                    }
                    .monthAxis(content.wordsPerMonth.map(\.month))
                    .statsChart(identifier: "statsWordsChart")
                }
            }
        }
    }
}

// MARK: 6. Places

/// The most common places by entries; a row opens the Places page on that place, with its entries.
struct StatsPlacesSection: View {
    let places: [PlaceGroupStat]

    var body: some View {
        StatsSection("Places", id: "statsPlaces") {
            StatsCard {
                if places.isEmpty {
                    StatsNote(text: "No places yet.")
                } else {
                    ForEach(Array(places.enumerated()), id: \.offset) { index, place in
                        if index > 0 { Divider() }
                        NavigationLink(
                            value: TimelineRoute.places(PlacesFocus(center: place.center, entryIDs: place.entryIDs))
                        ) {
                            HStack(spacing: 10) {
                                Image(systemName: "mappin.and.ellipse")
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                                StatsValueRow(title: place.name, value: CalendarCopy.entryCount(place.entryIDs.count))
                                StatsChevron()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("statsPlaceRow")
                    }
                }
            }
        }
    }
}

// MARK: 7. Moods

/// The most common mood words (the mood check-ins' and Apple Journal's), their months, and "Suggest moods" (when the
/// app has a mood model), which opens the suggestions page. With no moods yet, only "Suggest moods".
struct StatsMoodsSection: View {
    let content: ContentStats
    var canSuggestMoods = false

    /// The color dot of a mood word: it grows with the text size, up to a limit.
    @ScaledMetric(relativeTo: .body) private var dot: CGFloat = 10

    var body: some View {
        let words = content.topMoods.map(\.word)
        let months = StatsChart.months(from: content.moodMonths.map(\.month))
        let hasMoods = !content.topMoods.isEmpty
        StatsSection(
            "Moods", id: "statsMoods", footer: hasMoods ? "From your moods and Apple Journal's mood data." : nil
        ) {
            if hasMoods {
                StatsCard {
                    ForEach(Array(content.topMoods.enumerated()), id: \.offset) { index, mood in
                        if index > 0 { Divider() }
                        HStack(spacing: 10) {
                            Circle()
                                .fill(StatsChart.moodColor(index))
                                .frame(width: min(dot, 20), height: min(dot, 20))
                                .accessibilityHidden(true)
                            StatsValueRow(title: mood.word, value: CalendarCopy.entryCount(mood.count))
                        }
                        .accessibilityIdentifier("statsMoodRow")
                    }
                }
            }
            if !content.moodMonths.isEmpty {
                StatsCard {
                    StatsChartTitle("Moods by month")
                    Chart {
                        ForEach(Array(content.moodMonths.enumerated()), id: \.offset) { _, mood in
                            BarMark(
                                x: .value("Month", StatsChart.date(mood.month), unit: .month),
                                y: .value("Entries", mood.count), width: StatsChart.monthBarWidth(months.count))
                                .foregroundStyle(by: .value("Mood", mood.word))
                                .accessibilityLabel("\(StatsChart.monthTitle(mood.month)), \(mood.word)")
                                .accessibilityValue(CalendarCopy.entryCount(mood.count))
                        }
                    }
                    .chartForegroundStyleScale(domain: words, range: words.indices.map { StatsChart.moodColor($0) })
                    .chartLegend(position: .bottom, alignment: .leading)
                    .chartYAxis {
                        AxisMarks(position: .leading, values: .automatic(desiredCount: 3))
                    }
                    .monthAxis(months)
                    .statsChart(identifier: "statsMoodChart")
                }
            }
            if canSuggestMoods {
                StatsCard {
                    NavigationLink(value: TimelineRoute.moodSuggestions) {
                        HStack(spacing: 10) {
                            Image(systemName: "sparkles")
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                            Text(MoodSuggestionsCopy.title)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            StatsChevron()
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("suggestMoodsButton")
                }
            }
        }
    }
}

// MARK: 8. Photos

/// Photos and videos of the entries, and per month.
struct StatsPhotosSection: View {
    let content: ContentStats

    var body: some View {
        StatsSection("Photos", id: "statsPhotos") {
            if content.photoCount + content.videoCount == 0 {
                StatsCard { StatsNote(text: "No photos yet.") }
            } else {
                StatsTileGrid(rows: [
                    [
                        StatsTileValue(title: "Photos", value: content.photoCount.formatted()),
                        StatsTileValue(title: "Videos", value: content.videoCount.formatted()),
                    ]
                ])
                let width = StatsChart.monthBarWidth(content.mediaPerMonth.count)
                StatsCard {
                    StatsChartTitle("Photos and videos by month")
                    Chart(content.mediaPerMonth, id: \.month) { month in
                        BarMark(
                            x: .value("Month", StatsChart.date(month.month), unit: .month),
                            y: .value("Count", month.photos), width: width)
                            .foregroundStyle(by: .value("Kind", "Photos"))
                            .accessibilityLabel("\(StatsChart.monthTitle(month.month)), Photos")
                            .accessibilityValue(month.photos.formatted())
                        BarMark(
                            x: .value("Month", StatsChart.date(month.month), unit: .month),
                            y: .value("Count", month.videos), width: width)
                            .foregroundStyle(by: .value("Kind", "Videos"))
                            .accessibilityLabel("\(StatsChart.monthTitle(month.month)), Videos")
                            .accessibilityValue(month.videos.formatted())
                    }
                    .chartForegroundStyleScale(["Photos": StatsChart.accent, "Videos": StatsChart.second])
                    .chartLegend(position: .bottom, alignment: .leading)
                    .chartYAxis {
                        AxisMarks(position: .leading, values: .automatic(desiredCount: 3))
                    }
                    .monthAxis(content.mediaPerMonth.map(\.month))
                    .statsChart(identifier: "statsPhotosChart")
                }
            }
        }
    }
}

// MARK: 9. On this day

/// The entries of today's month and day in earlier years, newest first; a row opens the entry.
struct StatsOnThisDaySection: View {
    let past: [PastEntry]
    let today: CalendarDay
    let model: StatsModel

    var body: some View {
        // Rows of entries that are still in the journal.
        let rows = past.compactMap { item in model.entry(item.id).map { (item: item, entry: $0) } }
        StatsSection("On this day", id: "statsOnThisDay") {
            StatsCard {
                if rows.isEmpty {
                    StatsNote(text: "No entries on this day in past years.")
                } else {
                    ForEach(Array(rows.enumerated()), id: \.element.item.id) { index, row in
                        if index > 0 { Divider() }
                        NavigationLink(value: TimelineRoute.entry(row.item.id)) {
                            HStack(alignment: .center, spacing: 8) {
                                StatsEntryRow(
                                    entry: row.entry, today: today,
                                    footer: EntryListRow.footer(
                                        day: row.item.day, title: row.entry.title,
                                        rest: [StatsCopy.yearsAgo(row.item.yearsAgo)]))
                                StatsChevron()
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("statsOnThisDayRow")
                    }
                }
            }
        }
    }
}

// MARK: Rows and charts

/// One entry (`EntryListRow`, as in search and on the Places page): the title, or the start of the text when there is
/// none, and `footer`.
private struct StatsEntryRow: View {
    let entry: Entry
    let today: CalendarDay
    let footer: String

    var body: some View {
        let content = EntryCardContent(entry: entry, today: today.text)
        EntryListRow(
            media: entry.media.first, tileSymbol: entry.places.isEmpty ? "text.alignleft" : "mappin.and.ellipse",
            title: content.title.map { AttributedString($0) }, footer: footer,
            text: content.title == nil ? MarkdownRendering.attributed(content.preview) : AttributedString())
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The title of a chart card.
struct StatsChartTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The Stats page's chart values and colors.
enum StatsChart {
    /// Month charts with more months than this scroll sideways.
    static let scrollingMonths = 24
    /// The months a scrolling chart shows at once.
    static let visibleMonths = 12

    static let accent = Color.accentColor
    /// The second series of a stacked chart (videos).
    static let second = Color.teal

    /// The mood words' colors, in the order of `topMoods`.
    private static let moodColors: [Color] = [.accentColor, .teal, .orange, .pink, .green, .brown]

    static func moodColor(_ index: Int) -> Color {
        moodColors[index % moodColors.count]
    }

    /// The month's first day at noon (`EntryDay.date(from:)`), the x value of a month.
    static func date(_ month: StatsMonth) -> Date {
        EntryDay.date(from: month.firstDay.text) ?? .distantPast
    }

    /// Noon on the 15th of the month: where a month's name sits on the axis, under its bar.
    static func middle(_ month: StatsMonth) -> Date {
        EntryDay.date(from: month.firstDay.adding(days: 14).text) ?? date(month)
    }

    /// Below this many months a month's bar keeps a fixed width, so one month is not one wide block.
    private static let fewMonths = 6

    /// The width of a month's bar in a chart of `count` months.
    static func monthBarWidth(_ count: Int) -> MarkDimension {
        count < fewMonths ? .fixed(28) : .automatic
    }

    /// "December 2026", for VoiceOver.
    static func monthTitle(_ month: StatsMonth) -> String {
        date(month).formatted(.dateTime.month(.wide).year())
    }

    /// Every month from the first through the last of `months` (sorted), so a chart's axis has no gaps.
    static func months(from months: [StatsMonth]) -> [StatsMonth] {
        guard let first = months.min(), let last = months.max() else { return [] }
        var all: [StatsMonth] = []
        var month = first
        while month <= last {
            all.append(month)
            month = StatsMonth(year: month.year, month: month.month + 1)
        }
        return all
    }

    /// The weekdays (1 = Sunday … 7 = Saturday) from `firstWeekday`.
    static func weekdays(from firstWeekday: Int) -> [Int] {
        let start = (1...7).contains(firstWeekday) ? firstWeekday : 1
        return (0..<7).map { (start - 1 + $0) % 7 + 1 }
    }

    /// "Sun", or "S" when `narrow`: a weekday on a chart's axis.
    static func weekdayMark(_ weekday: Int, narrow: Bool) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .current
        let names = narrow ? calendar.veryShortStandaloneWeekdaySymbols : calendar.shortStandaloneWeekdaySymbols
        return names[(weekday - 1 + 7) % 7]
    }
}

extension View {
    /// The x axis of a month chart: abbreviated months. With more than `StatsChart.scrollingMonths` months the chart
    /// scrolls sideways, `StatsChart.visibleMonths` at a time, and opens on the newest months.
    func monthAxis(_ months: [StatsMonth]) -> some View {
        modifier(StatsMonthAxis(months: months))
    }

    /// A chart's height (it grows with the text size, up to a limit) and its id for UI tests.
    func statsChart(identifier: String) -> some View {
        modifier(StatsChartFrame(identifier: identifier))
    }
}

private struct StatsMonthAxis: ViewModifier {
    let months: [StatsMonth]

    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        let scrolls = months.count > StatsChart.scrollingMonths
        let shown = scrolls ? StatsChart.visibleMonths : max(months.count, 1)
        // About 6 labels across, 3 at the largest text sizes.
        let step = max(1, Int((Double(shown) / (typeSize.isAccessibilitySize ? 3 : 6)).rounded(.up)))
        // The newest month always has its name; each name sits under its month's bar.
        let labeled = stride(from: months.count - 1, through: 0, by: -step).map { StatsChart.middle(months[$0]) }
        let isLarge = typeSize.isAccessibilitySize
        let axis = content.chartXAxis {
            AxisMarks(values: labeled) { value in
                // At the largest sizes the newest name ends under its bar, so it fits at the chart's trailing edge.
                AxisValueLabel(
                    format: .dateTime.month(.abbreviated),
                    anchor: isLarge && value.as(Date.self) == labeled.first ? .topTrailing : .top)
            }
        }
        if let first = months.first, let last = months.last {
            // Half a month of room at each end, so the names of the first and the newest month have room.
            let month = 30.44 * 86_400.0
            let start = StatsChart.date(first).addingTimeInterval(-month / 2)
            let end = StatsChart.date(StatsMonth(year: last.year, month: last.month + 1)).addingTimeInterval(month / 2)
            let padded = axis.chartXScale(domain: start...end)
            if scrolls {
                let length = (Double(StatsChart.visibleMonths) + 0.5) * month
                padded
                    .chartScrollableAxes(.horizontal)
                    .chartXVisibleDomain(length: length)
                    .chartScrollPosition(initialX: end.addingTimeInterval(-length))
            } else {
                padded
            }
        } else {
            axis
        }
    }
}

private struct StatsChartFrame: ViewModifier {
    let identifier: String

    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 180

    func body(content: Content) -> some View {
        content
            .frame(height: min(height, 340))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier)
    }
}
