import Foundation
import OpenJournalCore
import Testing

@testable import TimelinePlaces

private let p = GeoPosition(latitude: -23.5617, longitude: -46.6917)

private func journalPlace(_ name: String, address: String? = nil, at position: GeoPosition) -> Place {
    Place(
        name: name, address: address, latitude: position.latitude, longitude: position.longitude,
        source: .search)
}

/// One visit segment as iPhone JSON.
private func segment(_ start: String, _ end: String, at position: GeoPosition, type: String = "UNKNOWN")
    -> String
{
    """
    {"startTime":"\(start)","endTime":"\(end)","visit":{"probability":"0.9","topCandidate":{\
    "placeLocation":"geo:\(position.latitude),\(position.longitude)","semanticType":"\(type)"}}}
    """
}

@Test func windowIsFiveToFiveInEntryZone() {
    #expect(PlacePlanner.dayWindow(day: "2026-03-02", timeZone: "America/Sao_Paulo")
        == DateInterval(start: date("2026-03-02T08:00:00Z"), end: date("2026-03-03T08:00:00Z")))
    // Lisbon moves to summer time on 2026-03-29 at 01:00 UTC: the 28th has 23 hours.
    #expect(PlacePlanner.dayWindow(day: "2026-03-28", timeZone: "Europe/Lisbon")
        == DateInterval(start: date("2026-03-28T05:00:00Z"), end: date("2026-03-29T04:00:00Z")))
    #expect(PlacePlanner.dayWindow(day: "2026-03-29", timeZone: "Europe/Lisbon")
        == DateInterval(start: date("2026-03-29T04:00:00Z"), end: date("2026-03-30T04:00:00Z")))
    #expect(PlacePlanner.dayWindow(day: "2026-02-30", timeZone: "America/Sao_Paulo") == nil)
    #expect(PlacePlanner.dayWindow(day: "2026-03-02", timeZone: "Mars/Base") == nil)
}

@Test func windowFollowsSaoPauloDaylightSaving() throws {
    // 2018-11-04: clocks jumped from 00:00 to 01:00 (UTC-3 to UTC-2).
    // 2019-02-17: clocks went back from 00:00 to 23:00 of the 16th (UTC-2 to UTC-3).
    let zone = "America/Sao_Paulo"
    let expected: [(day: String, start: String, end: String, hours: Double)] = [
        ("2018-11-03", "2018-11-03T08:00:00Z", "2018-11-04T07:00:00Z", 23),
        ("2018-11-04", "2018-11-04T07:00:00Z", "2018-11-05T07:00:00Z", 24),
        ("2019-02-16", "2019-02-16T07:00:00Z", "2019-02-17T08:00:00Z", 25),
        ("2019-02-17", "2019-02-17T08:00:00Z", "2019-02-18T08:00:00Z", 24),
    ]
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: zone))
    for item in expected {
        let window = try #require(PlacePlanner.dayWindow(day: item.day, timeZone: zone))
        #expect(window == DateInterval(start: date(item.start), end: date(item.end)), "\(item.day)")
        #expect(window.duration == item.hours * 3600, "\(item.day)")
        let start = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: window.start)
        let end = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: window.end)
        let day = item.day.split(separator: "-").map { Int($0)! }
        #expect(start == DateComponents(year: day[0], month: day[1], day: day[2], hour: 5, minute: 0))
        let next = calendar.date(byAdding: .day, value: 1, to: calendar.date(from: start)!)!
        #expect(end == calendar.dateComponents([.year, .month, .day, .hour, .minute], from: next))
        #expect(end.hour == 5 && end.minute == 0)
    }
}

@Test func visitAcrossFiveGoesToBothDays() {
    let first = entry(day: "2026-03-01")
    let second = entry(day: "2026-03-02")

    let across = visit("2026-03-02T04:30:00-03:00", minutes: 60, at: p)
    var plan = PlacePlanner.plan(entries: [first, second], unreadable: 0, visits: [across])
    #expect(plan.entries.map(\.entryId) == [first.id, second.id])
    #expect(plan.entries.map { $0.places.map(\.seconds) } == [[1800], [1800]])

    let early = visit("2026-03-02T03:00:00-03:00", minutes: 119, at: p)
    plan = PlacePlanner.plan(entries: [first, second], unreadable: 0, visits: [early])
    #expect(plan.entries.map(\.entryId) == [first.id])
    #expect(plan.counts.noVisits == 1)

    let nextMorning = visit("2026-03-03T05:00:00-03:00", minutes: 60, at: p)
    plan = PlacePlanner.plan(entries: [second], unreadable: 0, visits: [nextMorning])
    #expect(plan.entries.isEmpty)
    #expect(plan.counts.noVisits == 1)
}

@Test func timeCountsOnlyInsideTheWindow() throws {
    let day = entry(day: "2026-03-02")
    let night = visit("2026-03-01T20:00:00-03:00", minutes: 13 * 60, at: p, kind: .home)
    let plan = PlacePlanner.plan(entries: [day], unreadable: 0, visits: [night])
    let place = try #require(plan.entries.first?.places.first)
    #expect(place.seconds == 14400)
    #expect(place.kind == .home)
    #expect(place.firstStart == date("2026-03-01T20:00:00-03:00"))
}

@Test func onlyEntriesWithoutPlacesChange() {
    let kept = entry(day: "2026-03-02", places: [journalPlace("Casa", at: p.moved(northMeters: 5000))])
    let empty = entry(day: "2026-03-02")
    let plan = PlacePlanner.plan(
        entries: [kept, empty], unreadable: 0,
        visits: [visit("2026-03-02T09:00:00-03:00", minutes: 60, at: p)])
    #expect(plan.entries.map(\.entryId) == [empty.id])
    #expect(plan.counts.withPlaces == 1)
    #expect(plan.counts.toChange == 1)
}

@Test func noVisitDayIsNoChange() {
    let plan = PlacePlanner.plan(
        entries: [entry(day: "2026-03-05")], unreadable: 0,
        visits: [visit("2026-03-02T09:00:00-03:00", minutes: 60, at: p)])
    #expect(plan.entries.isEmpty)
    #expect(plan.counts.noVisits == 1)
    #expect(plan.counts.toChange == 0)
    #expect(plan.counts.places == 0)
}

@Test func badDayOrZoneIsLeftAlone() {
    let entries = [
        entry(day: "2026-02-30"),
        entry(day: "02/03/2026"),
        entry(day: "2026-03-02", zone: "Mars/Base"),
        entry(day: "2026-03-02", zone: "Mars/Base", places: [journalPlace("Casa", at: p)]),
    ]
    let plan = PlacePlanner.plan(
        entries: entries, unreadable: 0,
        visits: [visit("2026-03-02T09:00:00-03:00", minutes: 60, at: p)])
    #expect(plan.entries.isEmpty)
    #expect(plan.counts.badDayOrZone == 3)
    #expect(plan.counts.withPlaces == 1)
}

@Test func mergesWithin150Meters() {
    let near = p.moved(northMeters: 149)
    let far = p.moved(northMeters: 151)
    let plan = PlacePlanner.plan(
        entries: [entry(day: "2026-03-02")], unreadable: 0,
        visits: [
            visit("2026-03-02T09:00:00-03:00", minutes: 60, at: p),
            visit("2026-03-02T11:00:00-03:00", minutes: 60, at: near, kind: .home),
            visit("2026-03-02T13:00:00-03:00", minutes: 60, at: far),
        ])
    #expect(
        plan.entries.first?.places == [
            PlannedPlace(
                position: p, kind: .home, firstStart: date("2026-03-02T09:00:00-03:00"),
                seconds: 7200, journalName: nil),
            PlannedPlace(
                position: far, kind: .other, firstStart: date("2026-03-02T13:00:00-03:00"),
                seconds: 3600, journalName: nil),
        ])
}

@Test func mergedTimeIsTheUnionOfTheVisits() throws {
    // The same stay seen twice (for example in two overlapping export files) counts once.
    let plan = PlacePlanner.plan(
        entries: [entry(day: "2026-03-02")], unreadable: 0,
        visits: [
            visit("2026-03-02T09:00:00-03:00", minutes: 60, at: p),
            visit("2026-03-02T09:30:00-03:00", minutes: 60, at: p),
        ])
    let places = try #require(plan.entries.first?.places)
    #expect(places.count == 1)
    #expect(places.first?.seconds == 5400)
}

@Test func visitJoinsTheNearestGroup() throws {
    // 120 m from the first group, 80 m from the second: it joins the second.
    let second = p.moved(northMeters: 200)
    let plan = PlacePlanner.plan(
        entries: [entry(day: "2026-03-02")], unreadable: 0,
        visits: [
            visit("2026-03-02T09:00:00-03:00", minutes: 60, at: p),
            visit("2026-03-02T10:00:00-03:00", minutes: 60, at: second),
            visit("2026-03-02T11:00:00-03:00", minutes: 30, at: p.moved(northMeters: 120)),
        ])
    let places = try #require(plan.entries.first?.places)
    #expect(places.map(\.position) == [p, second])
    #expect(places.map(\.seconds) == [3600, 5400])
}

@Test func mergesAnchorToTheFirstVisit() throws {
    // A chain 120 m apart: the third visit is 240 m from the group's first visit, so it starts a
    // second place (the group's position never moves).
    let plan = PlacePlanner.plan(
        entries: [entry(day: "2026-03-02")], unreadable: 0,
        visits: [
            visit("2026-03-02T09:00:00-03:00", minutes: 60, at: p),
            visit("2026-03-02T10:00:00-03:00", minutes: 60, at: p.moved(northMeters: 120)),
            visit("2026-03-02T11:00:00-03:00", minutes: 60, at: p.moved(northMeters: 240)),
        ])
    let places = try #require(plan.entries.first?.places)
    #expect(places.map(\.position) == [p, p.moved(northMeters: 240)])
    #expect(places.map(\.seconds) == [7200, 3600])
}

@Test func shortOrUnlikelyVisitsDoNotCount() {
    let plan = PlacePlanner.plan(
        entries: [entry(day: "2026-03-02")], unreadable: 0,
        visits: [
            visit("2026-03-02T09:00:00-03:00", minutes: 19, at: p),
            visit("2026-03-02T11:00:00-03:00", minutes: 60, at: p, probability: 0.4),
        ])
    #expect(plan.entries.isEmpty)
    #expect(plan.counts.noVisits == 1)
}

@Test func fivePlacesWithMostTimeInTimeOrder() throws {
    let lengths = [210, 30, 180, 60, 150, 90, 120]
    var visits: [TimelineVisit] = []
    var start = date("2026-03-02T06:00:00-03:00")
    let iso = ISO8601DateFormatter()
    for (index, minutes) in lengths.enumerated() {
        visits.append(
            visit(iso.string(from: start), minutes: minutes, at: p.moved(northMeters: Double(index) * 1000)))
        start = start.addingTimeInterval(TimeInterval(minutes * 60))
    }
    let plan = PlacePlanner.plan(entries: [entry(day: "2026-03-02")], unreadable: 0, visits: visits)
    let places = try #require(plan.entries.first?.places)
    #expect(places.map(\.position) == [0, 2, 4, 5, 6].map { visits[$0].position })
    #expect(places.map(\.seconds) == [210, 180, 150, 90, 120].map { TimeInterval($0 * 60) })
}

@Test func journalNameWithin150Meters() throws {
    func named(_ journal: [Place]) throws -> PlannedPlace {
        let plan = PlacePlanner.plan(
            entries: [entry(day: "2026-01-10", places: journal), entry(day: "2026-03-02")],
            unreadable: 0, visits: [visit("2026-03-02T09:00:00-03:00", minutes: 60, at: p)])
        return try #require(plan.entries.first?.places.first)
    }

    let padaria = try named([journalPlace("Padaria", address: "Pinheiros", at: p.moved(northMeters: 120))])
    #expect(padaria.journalName == PlaceName(name: "Padaria", address: "Pinheiros"))
    #expect(padaria.position == p)

    #expect(try named([journalPlace("Padaria", at: p.moved(northMeters: 160))]).journalName == nil)

    let nearest = try named([
        journalPlace("Far", at: p.moved(northMeters: 140)),
        journalPlace("Near", at: p.moved(northMeters: -50)),
    ])
    #expect(nearest.journalName == PlaceName(name: "Near", address: nil))

    let fallbacks = [
        journalPlace("Place", at: p.moved(northMeters: 10)),
        journalPlace("Visited place", at: p.moved(northMeters: 10)),
        journalPlace("  ", at: p.moved(northMeters: 10)),
        // A hand edit: other case, spaces around.
        journalPlace("visited place", at: p.moved(northMeters: 10)),
        journalPlace(" PLACE ", at: p.moved(northMeters: 10)),
    ]
    #expect(try named(fallbacks).journalName == nil)
    #expect(
        try named(fallbacks + [journalPlace("Padaria", at: p.moved(northMeters: 120))]).journalName
            == PlaceName(name: "Padaria", address: nil))
}

@Test func sameDayEntriesGetTheSamePlaces() {
    let morning = entry(day: "2026-03-02", body: "Morning.")
    let evening = entry(day: "2026-03-02", body: "Evening.")
    let plan = PlacePlanner.plan(
        entries: [morning, evening], unreadable: 0,
        visits: [
            visit("2026-03-02T09:00:00-03:00", minutes: 60, at: p),
            visit("2026-03-02T12:00:00-03:00", minutes: 90, at: p.moved(northMeters: 2000)),
        ])
    #expect(plan.entries.map(\.entryId) == [morning.id, evening.id])
    #expect(plan.entries[0].places.count == 2)
    #expect(plan.entries[0].places == plan.entries[1].places)
}

@Test func twoFilesGiveTheSamePlacesAsOne() throws {
    let other = p.moved(northMeters: 3000)
    let fileA = "[" + [
        segment("2026-03-02T09:00:00.000-03:00", "2026-03-02T10:30:00.000-03:00", at: p, type: "HOME"),
        segment("2026-03-02T12:00:00.000-03:00", "2026-03-02T13:00:00.000-03:00", at: other),
    ].joined(separator: ",") + "]"
    let fileB = "[" + [
        segment("2026-03-02T12:00:00.000-03:00", "2026-03-02T13:00:00.000-03:00", at: other),
        segment("2026-03-02T15:00:00.000-03:00", "2026-03-02T15:10:00.000-03:00", at: p.moved(northMeters: 6000)),
    ].joined(separator: ",") + "]"
    let files = TempFiles()
    defer { files.remove() }
    let a = files.write(fileA)
    let b = files.write(fileB)
    let entries = [entry(day: "2026-03-02")]

    let one = PlacePlanner.plan(entries: entries, unreadable: 0, visits: try TimelineReader.read(files: [a]).visits)
    let two = PlacePlanner.plan(
        entries: entries, unreadable: 0, visits: try TimelineReader.read(files: [a, b]).visits)
    #expect(one.entries.first?.places.count == 2)
    #expect(one.entries == two.entries)
}

@Test func countsAddUp() {
    let entries = [
        entry(day: "2026-01-10", places: [journalPlace("Padaria", at: p.moved(northMeters: 100))]),
        entry(day: "2026-03-02"),
        entry(day: "2026-03-03"),
        entry(day: "2026-03-09"),
        entry(day: "2026-03-02", zone: "Mars/Base"),
    ]
    let visits = [
        visit("2026-03-02T09:00:00-03:00", minutes: 60, at: p),
        visit("2026-03-02T12:00:00-03:00", minutes: 60, at: p.moved(northMeters: 2000)),
        visit("2026-03-03T09:00:00-03:00", minutes: 60, at: p.moved(northMeters: 4000)),
    ]
    let plan = PlacePlanner.plan(entries: entries, unreadable: 3, visits: visits)
    let counts = plan.counts
    #expect(
        counts
            == PlanCounts(
                entries: 5, unreadable: 3, withPlaces: 1, toChange: 2, noVisits: 1, badDayOrZone: 1,
                places: 3, journalNames: 1, toName: 2))
    #expect(counts.entries == counts.withPlaces + counts.toChange + counts.noVisits + counts.badDayOrZone)
    #expect(counts.places == counts.journalNames + counts.toName)
    #expect(counts.places == plan.entries.reduce(0) { $0 + $1.places.count })
    #expect(
        counts.lines == [
            "Journal: 5 entries; 1 have places and stay as they are; 3 more do not open and stay as they are.",
            "Entries to change: 2 (places to add: 3). No visit on their day: 1. Day or time zone not readable: 1.",
        ])
}
