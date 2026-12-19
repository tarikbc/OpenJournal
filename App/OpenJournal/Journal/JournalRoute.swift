import Foundation
import OpenJournalCore

/// Where a journal day opens (a calendar tap, a day to fill, later a reminder): a new entry on an empty day, the one
/// entry of the day, or the list of the day's entries. The calendar's "Write the weekly review" opens the review entry.
enum JournalRoute: Equatable, Identifiable {
    /// Today's photos on that day, then the editor with that day.
    case newEntry(day: String)
    /// The reading view of the entry.
    case entry(UUID)
    /// The list of the entries of that day.
    case day(String)
    /// The editor at once (no Today's photos) with a new entry on that Sunday, titled and filled from the week in
    /// review (`AppModel.openReview(day:)`).
    case review(day: String)

    var id: String {
        switch self {
        case .newEntry(let day): "newEntry-\(day)"
        case .entry(let id): "entry-\(id.uuidString)"
        case .day(let day): "day-\(day)"
        case .review(let day): "review-\(day)"
        }
    }
}

/// The pages pushed on the timeline's navigation stack.
enum TimelineRoute: Hashable {
    /// The reading view (screen 4).
    case entry(UUID)
    /// The map of one entry's places, or of its photo spots when it has no place (from the reading view's map card).
    case entryMap(UUID)
    /// The calendar with the streaks.
    case calendar
    /// The entries of one journal day ("yyyy-MM-dd").
    case day(String)
    /// The empty days from the habit start to yesterday.
    case daysToFill
    /// Every entry on one map (G2); a focus opens on a place with its entries.
    case places(PlacesFocus?)
    /// The Stats page (G4), from the calendar.
    case stats
    /// "Suggest moods", from the Stats page's Moods.
    case moodSuggestions
}

/// Where the Places page opens: a region around `center`, with the sheet of `entryIDs` open.
struct PlacesFocus: Hashable, Sendable {
    let center: GeoPoint
    let entryIDs: [UUID]
}
