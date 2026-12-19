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

    @Test func accessMapping() {
        #expect(EventKitReader.access(.fullAccess) == .allowed)
        #expect(EventKitReader.access(.notDetermined) == .notAsked)
        #expect(EventKitReader.access(.denied) == .denied)
        #expect(EventKitReader.access(.restricted) == .denied)
        #expect(EventKitReader.access(.writeOnly) == .denied)
    }

    @Test func eventFactsRules() {
        let facts = EventKitReader.facts([
            Self.event("a", "Standup", 9, declined: true), Self.event("b", "Dentist", 17),
            Self.event("c", "Holiday", 0, allDay: true), Self.event("d", "Lunch", 12, 30),
        ])
        #expect(facts.map(\.title) == ["Holiday", "Lunch", "Dentist"])
        #expect(facts.first?.isAllDay == true)

        let many = (0..<10).map { Self.event("e\($0)", "Event \($0)", 8 + $0 / 2, $0 % 2 * 30) }
        #expect(EventKitReader.facts(many).count == DayItems.maxEvents)
        #expect(DayItems.maxEvents == 8)

        // Two repeats of one event have the same event id and different starts.
        let repeats = EventKitReader.facts([Self.event("r", "Yoga", 7), Self.event("r", "Yoga", 18)])
        #expect(repeats.count == 2)
        #expect(Set(repeats.map(\.id)).count == 2)
    }
}
