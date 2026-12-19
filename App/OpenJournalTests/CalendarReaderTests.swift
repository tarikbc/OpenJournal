import EventKit
import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The calendar part of the "Your day" card: the system's access status maps to three states, and the events of a day
/// are cleaned up (no declined events, all-day first, at most 8). Only fake events: never the iPhone's calendars.
struct CalendarReaderTests {
    private static let zone = TimeZone(identifier: "America/Sao_Paulo")!

    /// `hour:minute` on 2026-12-19 on the São Paulo clock.
    private static func at(_ hour: Int, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: hour, minute: minute))
        else { preconditionFailure("not a time") }
        return date
    }

    private static func event(
        _ id: String, _ title: String, _ hour: Int, _ minute: Int = 0, allDay: Bool = false, declined: Bool = false
    ) -> EventSnapshot {
        EventSnapshot(
            id: id, title: title, start: at(hour, minute), end: at(hour + 1, minute), isAllDay: allDay,
            isDeclined: declined)
    }

    /// The journal day 2026-12-19: 05:00 to 05:00.
    private static let window = DateInterval(start: at(5), end: at(5).addingTimeInterval(86_400))

    private static func day(_ offset: Int, _ hour: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: 19 + offset, hour: hour))!
    }

    @Test func nextDaysAllDayEventIsLeftOut() {
        func allDay(_ id: String, _ title: String, _ from: Int, _ to: Int) -> EventSnapshot {
            EventSnapshot(
                id: id, title: title, start: Self.day(from, 0), end: Self.day(to, 0), isAllDay: true,
                isDeclined: false)
        }
        let facts = EventKitReader.facts(
            [
                allDay("t", "Tomorrow", 1, 2), allDay("d", "Today", 0, 1), allDay("m", "Trip", -1, 1),
                EventSnapshot(
                    id: "l", title: "Late", start: Self.day(1, 1), end: Self.day(1, 2), isAllDay: false,
                    isDeclined: false),
            ], in: Self.window)
        #expect(facts.map(\.title) == ["Trip", "Today", "Late"])
    }

    @Test func accessMapping() {
        #expect(EventKitReader.access(.fullAccess) == .allowed)
        #expect(EventKitReader.access(.notDetermined) == .notAsked)
        #expect(EventKitReader.access(.denied) == .denied)
        #expect(EventKitReader.access(.restricted) == .denied)
        #expect(EventKitReader.access(.writeOnly) == .denied)
    }

    /// The app makes its reader at launch; the reader makes its `EKEventStore` only on first use (a request, or a
    /// read with access). The launch and an access check make none.
    @Test func storeIsMadeOnFirstUse() {
        let reader = EventKitReader()
        #expect(!reader.hasStore)
        _ = reader.access()
        #expect(!reader.hasStore)
    }

    @Test func eventFactsRules() {
        let facts = EventKitReader.facts([
            Self.event("a", "Standup", 9, declined: true), Self.event("b", "Dentist", 17),
            Self.event("c", "Holiday", 0, allDay: true), Self.event("d", "Lunch", 12, 30),
        ], in: Self.window)
        #expect(facts.map(\.title) == ["Holiday", "Lunch", "Dentist"])
        #expect(facts.first?.isAllDay == true)

        let many = (0..<10).map { Self.event("e\($0)", "Event \($0)", 8 + $0 / 2, $0 % 2 * 30) }
        #expect(EventKitReader.facts(many, in: Self.window).count == DayItems.maxEvents)
        #expect(DayItems.maxEvents == 8)

        // Equal starts: by title, then id.
        let ties = EventKitReader.facts(
            [Self.event("1", "B", 0, allDay: true), Self.event("2", "A", 0, allDay: true)], in: Self.window)
        #expect(ties.map(\.title) == ["A", "B"])

        // Two repeats of one event have the same event id and different starts.
        let repeats = EventKitReader.facts([Self.event("r", "Yoga", 7), Self.event("r", "Yoga", 18)], in: Self.window)
        #expect(repeats.count == 2)
        #expect(Set(repeats.map(\.id)).count == 2)
    }
}
