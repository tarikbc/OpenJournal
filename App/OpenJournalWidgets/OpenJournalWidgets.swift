import SwiftUI
import WidgetKit

/// The widgets: Today (Home, small), Last 7 days (Home, medium) and Streak (Lock screen). They run without Face ID
/// and never open the journal: they read only the plain day marker (`HabitMarker`) in the App Group, and show whether
/// today's journal day has an entry, the streak and the last 7 journal days (`JournalGlance`). A tap opens
/// `openjournal://today` (`JournalLink`): the app asks for Face ID, then opens today's entry or a new one.
@main
struct OpenJournalWidgets: WidgetBundle {
    var body: some Widget {
        TodayWidget()
        WeekWidget()
        StreakWidget()
    }
}

struct TodayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "OpenJournalToday", provider: GlanceProvider()) { entry in
            GlanceWidgetView(entry: entry)
        }
        .configurationDisplayName("Today")
        .description("Whether today has an entry, and your streak.")
        .supportedFamilies([.systemSmall])
    }
}

struct WeekWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "OpenJournalWeek", provider: GlanceProvider()) { entry in
            GlanceWidgetView(entry: entry)
        }
        .configurationDisplayName("Last 7 days")
        .description("The last 7 journal days and your streak.")
        .supportedFamilies([.systemMedium])
    }
}

struct StreakWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "OpenJournalStreak", provider: GlanceProvider()) { entry in
            GlanceWidgetView(entry: entry)
        }
        .configurationDisplayName("Streak")
        .description("Your streak, and whether today has an entry.")
        .supportedFamilies([.accessoryCircular, .accessoryInline, .accessoryRectangular])
    }
}

struct GlanceEntry: TimelineEntry {
    let date: Date
    /// Nil while the marker cannot be read (before the first unlock after a restart): the widget shows a redacted
    /// sample, no facts.
    let glance: JournalGlance?
}

/// Reads the marker and makes the timeline: now, the next midnight and the next 05:00 (`JournalGlance.timeline`), so
/// "Today", the streak and the dots roll over without the app. The app asks for a new timeline after each change of
/// the marker and at each unlock.
struct GlanceProvider: TimelineProvider {
    /// How soon to try again when the marker cannot be read.
    static let retry: TimeInterval = 15 * 60

    func placeholder(in context: Context) -> GlanceEntry {
        GlanceEntry(date: Date(), glance: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (GlanceEntry) -> Void) {
        let now = Date()
        let glance = Self.marker().map { JournalGlance(marker: $0, at: now) }
        completion(GlanceEntry(date: now, glance: glance ?? (context.isPreview ? .sample : nil)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<GlanceEntry>) -> Void) {
        let now = Date()
        guard let marker = Self.marker() else {
            let retry = now.addingTimeInterval(Self.retry)
            completion(Timeline(entries: [GlanceEntry(date: now, glance: nil)], policy: .after(retry)))
            return
        }
        let entries = JournalGlance.timeline(marker: marker, now: now).map {
            GlanceEntry(date: $0.date, glance: $0.glance)
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }

    /// The marker in the App Group: `.empty` when the app has not written one yet; nil when it cannot be read now or
    /// there is no App Group.
    static func marker() -> HabitMarker.Content? {
        HabitMarker.shared()?.readIfAvailable()
    }
}
