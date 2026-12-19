import EventKit
import Foundation
import OpenJournalCore

/// Whether OpenJournal may read the calendars.
enum CalendarAccess: Sendable, Equatable {
    case notAsked, allowed, denied
}

/// What the "Your day" card reads from the calendars. Read only: nothing is ever written to a calendar, and nothing
/// read here is stored, logged or sent anywhere.
protocol CalendarReading: Sendable {
    func access() -> CalendarAccess
    /// Shows the system's calendar access sheet when it was not shown yet; gives the access after it.
    func requestAccess() async -> CalendarAccess
    /// The events that overlap `interval`, ready for the card. Empty without access.
    func events(in interval: DateInterval) async -> [EventFact]
}

/// One calendar event as EventKit gave it, before the card's rules.
struct EventSnapshot: Sendable, Equatable {
    var id: String
    var title: String
    var start: Date
    var end: Date
    var isAllDay: Bool
    var isDeclined: Bool
}

/// The calendars through EventKit (full access, read only).
///
/// The app makes one reader at launch, but the reader makes its `EKEventStore` only on first use (the access request,
/// or a read with access), then keeps it for the app's life. An access check needs no store.
final class EventKitReader: CalendarReading, @unchecked Sendable {
    // `lock` guards `madeStore`. EKEventStore itself is safe to use from any thread for these reads.
    private let lock = NSLock()
    private var madeStore: EKEventStore?

    /// The one store, made on the first call.
    private var store: EKEventStore {
        lock.withLock {
            if let madeStore { return madeStore }
            let store = EKEventStore()
            madeStore = store
            return store
        }
    }

    /// The store is made (for tests).
    var hasStore: Bool {
        lock.withLock { madeStore != nil }
    }

    func access() -> CalendarAccess {
        Self.access(EKEventStore.authorizationStatus(for: .event))
    }

    func requestAccess() async -> CalendarAccess {
        do {
            return try await store.requestFullAccessToEvents() ? .allowed : .denied
        } catch {
            return .denied
        }
    }

    static func access(_ status: EKAuthorizationStatus) -> CalendarAccess {
        switch status {
        case .fullAccess: .allowed
        case .notDetermined: .notAsked
        default: .denied
        }
    }

    func events(in interval: DateInterval) async -> [EventFact] {
        guard access() == .allowed else { return [] }
        let store = store
        let predicate = store.predicateForEvents(withStart: interval.start, end: interval.end, calendars: nil)
        let snapshots = store.events(matching: predicate).map { event in
            EventSnapshot(
                id: event.eventIdentifier ?? event.calendarItemIdentifier, title: event.title ?? "",
                start: event.startDate, end: event.endDate, isAllDay: event.isAllDay,
                isDeclined: event.attendees?.first(where: \.isCurrentUser)?.participantStatus == .declined)
        }
        return Self.facts(snapshots, in: interval)
    }

    /// Declined events are left out. A timed event stays when it overlaps `interval`; an all-day event only when it
    /// starts at or before the interval's start (the day's own, or a longer one that began earlier), so the next
    /// calendar day's all-day events (they start at 00:00, inside the window) are dropped. All-day events come first,
    /// then by start, then title and id; at most `DayItems.maxEvents`. The id is the event's id and its start in
    /// whole seconds, so the repeats of one event differ.
    static func facts(_ events: [EventSnapshot], in interval: DateInterval) -> [EventFact] {
        events.filter { !$0.isDeclined && (!$0.isAllDay || $0.start <= interval.start) }
            .sorted { a, b in
                if a.isAllDay != b.isAllDay { return a.isAllDay }
                if a.start != b.start { return a.start < b.start }
                return (a.title, a.id) < (b.title, b.id)
            }
            .prefix(DayItems.maxEvents)
            .map {
                EventFact(
                    id: "\($0.id)-\(Int($0.start.timeIntervalSince1970))", title: $0.title, start: $0.start,
                    end: $0.end, isAllDay: $0.isAllDay)
            }
    }
}
