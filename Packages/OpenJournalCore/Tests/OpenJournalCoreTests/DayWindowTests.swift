import Foundation
import Testing

@testable import OpenJournalCore

struct DayWindowTests {
    @Test func dayWindowKeepsLocalDay() throws {
        let w = try DayWindow(day: "2026-12-16")
        #expect(w.contains(localDateTime: "2026-12-16T23:30:00.000Z"))  // Sao Paulo, UTC 02:30 next day
        #expect(!w.contains(localDateTime: "2026-12-17T00:10:00.000Z"))
        #expect(w.contains(localDateTime: "2026-12-16T08:00:00.000Z"))  // Tokyo, UTC 23:00 on the 15th
    }

    @Test func utcRangeCoversAllZones() throws {
        let r = try DayWindow(day: "2026-12-16").utcQueryRange
        #expect(r.gte == ISO8601DateFormatter().date(from: "2026-12-15T10:00:00Z"))
        #expect(r.lt == ISO8601DateFormatter().date(from: "2026-12-17T12:00:00Z"))
    }

    @Test func monthEndRollsOver() throws {
        let r = try DayWindow(day: "2026-12-31").utcQueryRange
        #expect(r.lt == ISO8601DateFormatter().date(from: "2027-01-01T12:00:00Z"))
    }

    @Test func invalidDayThrows() {
        for bad in ["", "2026-13-01", "2026-02-30", "2026-1-01", "20261216", "2026-12-16T00", "abcd-ef-gh"] {
            #expect(throws: DayWindow.Invalid.self) { _ = try DayWindow(day: bad) }
        }
    }
}
