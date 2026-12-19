import OpenJournalCore
import SwiftUI
import WidgetKit

/// One widget's look for its family. Plain facts only: today written or not, the streak, the last 7 days.
struct GlanceWidgetView: View {
    let entry: GlanceEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content(entry.glance ?? .sample)
            .redacted(reason: entry.glance == nil ? .placeholder : [])
            // The app's accent (light and dark); the widget host's own tint is the system blue.
            .tint(Color("AccentColor"))
            .widgetURL(JournalLink.today)
            .containerBackground(for: .widget) {
                if family.isAccessory { Color.clear } else { Color(uiColor: .systemBackground) }
            }
    }

    @ViewBuilder private func content(_ glance: JournalGlance) -> some View {
        switch family {
        case .systemMedium: WeekView(glance: glance)
        case .accessoryCircular: CircularView(glance: glance)
        case .accessoryInline: InlineView(glance: glance)
        case .accessoryRectangular: RectangularView(glance: glance)
        default: TodayView(glance: glance)
        }
    }
}

extension WidgetFamily {
    var isAccessory: Bool {
        switch self {
        case .accessoryCircular, .accessoryInline, .accessoryRectangular: true
        default: false
        }
    }
}

/// Home, small: "Today ✓" or "Write today", and the streak.
struct TodayView: View {
    let glance: JournalGlance

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: glance.todayWritten ? "checkmark.circle.fill" : "square.and.pencil")
                .font(.title)
                .foregroundStyle(.tint)
                .widgetAccentable()
            Spacer(minLength: 0)
            Text(glance.todayText)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            StreakLabel(glance: glance)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(glance.accessibilityText)
    }
}

/// Home, medium: the streak, a "Write" link, and the last 7 journal days as dots with weekday initials.
struct WeekView: View {
    let glance: JournalGlance

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Last 7 days")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    StreakLabel(glance: glance)
                        .font(.headline)
                }
                Spacer(minLength: 8)
                Link(destination: JournalLink.today) {
                    Label(
                        glance.todayWritten ? "Today" : "Write",
                        systemImage: glance.todayWritten ? "checkmark" : "square.and.pencil"
                    )
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.tint.opacity(0.15), in: Capsule())
                    .foregroundStyle(.tint)
                }
                .widgetAccentable()
                .accessibilityLabel(glance.todayWritten ? "Open today's entry" : "Write today's entry")
            }
            Spacer(minLength: 8)
            HStack(spacing: 0) {
                ForEach(glance.dots) { dot in
                    DotView(dot: dot)
                        .frame(maxWidth: .infinity)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.dotsLabel(glance))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// "Last 7 days: 5 with an entry. Today is not written yet."
    static func dotsLabel(_ glance: JournalGlance) -> String {
        let written = glance.dots.filter(\.written).count
        return "Last 7 days: \(written) with an entry. "
            + (glance.todayWritten ? "Today is written." : "Today is not written yet.")
    }
}

/// A journal day of the last 7: filled with the accent color when it has an entry; today has a ring and a bold initial.
struct DotView: View {
    let dot: JournalGlance.Dot

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                if dot.written {
                    Circle().fill(.tint).widgetAccentable()
                } else {
                    Circle().fill(.quaternary)
                }
                if dot.isToday {
                    Circle().strokeBorder(.primary, lineWidth: 2).padding(-4)
                }
            }
            .frame(width: 22, height: 22)
            .padding(4)
            Text(JournalGlance.initial(of: dot.day))
                .font(.caption2.weight(dot.isToday ? .bold : .regular))
                .foregroundStyle(dot.isToday ? .primary : .secondary)
        }
    }
}

/// A flame (SF Symbol) and "26 days", "1 day" or "No streak".
struct StreakLabel: View {
    let glance: JournalGlance

    var body: some View {
        Label(glance.streakText, systemImage: glance.streak > 0 ? "flame.fill" : "flame")
            .lineLimit(1)
            .minimumScaleFactor(0.7)
    }
}

/// Lock screen, circle: the streak number, with a check when today is written (a flame while it is not).
struct CircularView: View {
    let glance: JournalGlance

    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 0) {
                Image(systemName: glance.todayWritten ? "checkmark" : "flame.fill")
                    .font(.system(size: 12, weight: .bold))
                    .widgetAccentable()
                Text("\(glance.streak)")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
            .padding(4)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(glance.accessibilityText)
    }
}

/// Lock screen, one line above the time: "Journal: today ✓" or "Journal: write today".
struct InlineView: View {
    let glance: JournalGlance

    var body: some View {
        Label(glance.inlineText, systemImage: "book.closed")
            .accessibilityLabel(glance.accessibilityText)
    }
}

/// Lock screen, rectangle: "Journal", today, and the streak.
struct RectangularView: View {
    let glance: JournalGlance

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label("Journal", systemImage: "book.closed")
                .font(.headline)
                .widgetAccentable()
            Text(glance.todayText)
            StreakLabel(glance: glance)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(glance.accessibilityText)
    }
}

#Preview("Small", as: .systemSmall) {
    TodayWidget()
} timeline: {
    GlanceEntry(date: .now, glance: .sample)
}

#Preview("Medium", as: .systemMedium) {
    WeekWidget()
} timeline: {
    GlanceEntry(date: .now, glance: .sample)
}

#Preview("Circular", as: .accessoryCircular) {
    StreakWidget()
} timeline: {
    GlanceEntry(date: .now, glance: .sample)
}
