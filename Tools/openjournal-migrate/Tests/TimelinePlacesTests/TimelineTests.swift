import Foundation
import Testing

@testable import TimelinePlaces

private let iPhone = """
    [{"startTime":"2026-03-02T09:00:00.000-03:00","endTime":"2026-03-02T10:30:00.000-03:00",
      "visit":{"hierarchyLevel":"0","probability":"0.910000","topCandidate":{"placeID":"ChIJ-home",
      "placeLocation":"geo:-23.561700,-46.691700","probability":"0.950000","semanticType":"HOME"}}},
     {"startTime":"2026-03-02T10:30:00.000-03:00","endTime":"2026-03-02T10:50:00.000-03:00",
      "activity":{"start":"geo:-23.5617,-46.6917","end":"geo:-23.5573,-46.6834","topCandidate":{"type":"walking"}}},
     {"startTime":"2026-03-02T10:00:00.000-03:00","endTime":"2026-03-02T12:00:00.000-03:00",
      "timelinePath":[{"point":"geo:-23.5617,-46.6917","durationMinutesOffsetFromStartTime":"3"}]}]
    """

private let homeVisit = TimelineVisit(
    start: date("2026-03-02T12:00:00Z"), end: date("2026-03-02T13:30:00Z"),
    position: GeoPosition(latitude: -23.5617, longitude: -46.6917), placeID: "ChIJ-home",
    kind: .home, probability: 0.91)

/// One visit segment as iPhone JSON.
private func visit(
    _ start: String = "2026-03-02T09:00:00-03:00", _ end: String? = "2026-03-02T10:30:00-03:00",
    location: String = "\"geo:-23.5617,-46.6917\"", visitProbability: String? = "0.9",
    candidateProbability: String? = "0.9", extra: String = ""
) -> String {
    var segment = "{\"startTime\":\"\(start)\","
    if let end { segment += "\"endTime\":\"\(end)\"," }
    var inner: [String] = []
    if let visitProbability { inner.append("\"probability\":\(visitProbability)") }
    var candidate = ["\"placeLocation\":\(location)"]
    if let candidateProbability { candidate.append("\"probability\":\(candidateProbability)") }
    inner.append("\"topCandidate\":{\(candidate.joined(separator: ","))}")
    if !extra.isEmpty { inner.append(extra) }
    segment += "\"visit\":{\(inner.joined(separator: ","))}}"
    return segment
}

private func read(_ texts: String...) throws -> TimelineRead {
    let files = TempFiles()
    defer { files.remove() }
    return try TimelineReader.read(files: texts.map { files.write($0) })
}

@Test func readsIPhoneExport() throws {
    let read = try read(iPhone)
    #expect(read.visits == [homeVisit])
    #expect(
        read.counts
            == TimelineCounts(
                files: 1, segments: 3, visits: 1, unreadable: 0, duplicates: 0, short: 0,
                unlikely: 0, kept: 1))
}

@Test func readsAndroidExport() throws {
    let android = """
        {"semanticSegments":[{"startTime":"2026-03-02T09:00:00.000-03:00","endTime":"2026-03-02T10:30:00.000-03:00",
        "visit":{"hierarchyLevel":0,"probability":0.91,"topCandidate":{"placeId":"ChIJ-home","semanticType":"HOME",
        "probability":0.95,"placeLocation":{"latLng":"-23.5617000°, -46.6917000°"}}}}],"rawSignals":[],"userLocationProfile":{}}
        """
    #expect(try read(android).visits == [homeVisit])
}

@Test func numbersAsStringsOrNumbers() throws {
    let text = "[" + visit(visitProbability: "\"0.8\"", candidateProbability: "0.1") + "]"
    #expect(try read(text).visits.first?.probability == 0.8)
    let number = "[" + visit(visitProbability: "0.8", candidateProbability: "\"0.1\"") + "]"
    #expect(try read(number).visits.first?.probability == 0.8)
}

@Test func placeIdSpellings() throws {
    let a = "[" + visit().replacingOccurrences(of: "\"topCandidate\":{", with: "\"topCandidate\":{\"placeID\":\"A\",") + "]"
    let b = "[" + visit().replacingOccurrences(of: "\"topCandidate\":{", with: "\"topCandidate\":{\"placeId\":\"B\",") + "]"
    let c = "[" + visit() + "]"
    #expect(try read(a).visits.first?.placeID == "A")
    #expect(try read(b).visits.first?.placeID == "B")
    #expect(try read(c).visits.first?.placeID == nil)
}

@Test func semanticTypeToKind() {
    for home in ["HOME", "Home", "INFERRED_HOME", "Inferred Home"] {
        #expect(PlaceKind(semanticType: home) == .home)
    }
    for work in ["WORK", "INFERRED_WORK"] { #expect(PlaceKind(semanticType: work) == .work) }
    for other in ["UNKNOWN", "SEARCHED_ADDRESS"] { #expect(PlaceKind(semanticType: other) == .other) }
    #expect(PlaceKind(semanticType: nil) == .other)
}

@Test func timesWithAndWithoutFractions() throws {
    let text =
        "[" + visit("2026-03-02T09:00:00-03:00", "2026-03-02T10:30:00-03:00") + ","
        + visit("2026-03-02T12:00:00.000Z", "2026-03-02T13:30:00.000Z") + "]"
    let read = try read(text)
    #expect(read.visits.count == 1)
    #expect(read.counts.duplicates == 1)
    #expect(read.visits[0].start == date("2026-03-02T12:00:00Z"))
}

@Test func filtersShortAndUnlikely() throws {
    let day = "2026-03-02T"
    let items = [
        visit(day + "09:00:00Z", day + "09:19:59Z"),  // short
        visit(day + "10:00:00Z", day + "10:20:00Z"),  // kept
        visit(day + "11:00:00Z", day + "12:00:00Z", visitProbability: "0.49"),  // unlikely
        visit(day + "13:00:00Z", day + "14:00:00Z", visitProbability: "0.5"),  // kept
        visit(day + "15:00:00Z", day + "16:00:00Z", visitProbability: nil, candidateProbability: "0.7"),  // kept
        visit(day + "17:00:00Z", day + "18:00:00Z", visitProbability: nil, candidateProbability: nil),  // unlikely
        visit(day + "19:00:00Z", day + "19:10:00Z", visitProbability: "0.1"),  // short wins
    ]
    let counts = try read("[" + items.joined(separator: ",") + "]").counts
    #expect(
        counts
            == TimelineCounts(
                files: 1, segments: 7, visits: 7, unreadable: 0, duplicates: 0, short: 2,
                unlikely: 2, kept: 3))
}

@Test func badVisitsAreCountedNotFatal() throws {
    let day = "2026-03-02T"
    let items = [
        visit(day + "09:00:00Z", nil),
        visit(day + "11:00:00Z", day + "10:00:00Z"),
        visit(day + "12:00:00Z", day + "13:00:00Z", location: "\"geo:abc\""),
        visit(day + "14:00:00Z", day + "15:00:00Z", location: "\"geo:91,10\""),
        visit(day + "16:00:00Z", day + "17:00:00Z", visitProbability: "true", candidateProbability: "0.8"),
    ]
    let counts = try read("[" + items.joined(separator: ",") + "]").counts
    #expect(counts.unreadable == 4)
    #expect(counts.kept == 1)
    #expect(counts.visits == 5)
}

@Test func wrongTypedVisitIsAnUnreadableVisit() throws {
    let segments = [
        visit(),
        #"{"startTime":"2026-03-02T11:00:00Z","endTime":"2026-03-02T12:00:00Z","visit":"x"}"#,
        #"{"startTime":"2026-03-02T13:00:00Z","endTime":"2026-03-02T14:00:00Z","visit":42}"#,
        #"{"startTime":"2026-03-02T15:00:00Z","endTime":"2026-03-02T16:00:00Z","visit":[1]}"#,
        #"{"startTime":"2026-03-02T17:00:00Z","endTime":"2026-03-02T18:00:00Z","visit":null}"#,
    ]
    let counts = try read("[" + segments.joined(separator: ",") + "]").counts
    #expect(
        counts
            == TimelineCounts(
                files: 1, segments: 5, visits: 4, unreadable: 3, duplicates: 0, short: 0,
                unlikely: 0, kept: 1))
}

@Test func emptyFileIsRefusedAndAnEmptyListHasNoVisits() throws {
    #expect(throws: TimelineError.unreadableFile(index: 1)) { try read("") }
    #expect(throws: TimelineError.noVisits) { try read("[]") }
    #expect(throws: TimelineError.noVisits) { try read(#"{"semanticSegments":[]}"#) }
}

@Test func aShortDuplicateCountsOnceAsADuplicate() throws {
    let short = visit("2026-03-02T09:00:00Z", "2026-03-02T09:10:00Z")
    let counts = try read("[" + visit() + "," + short + "," + short + "]").counts
    #expect(
        counts
            == TimelineCounts(
                files: 1, segments: 3, visits: 3, unreadable: 0, duplicates: 1, short: 1,
                unlikely: 0, kept: 1))
}

@Test func wrongTypedFieldReadsAsAbsentOthersStillRead() throws {
    let text = """
        [{"startTime":"2026-03-02T09:00:00Z","endTime":"2026-03-02T10:30:00Z",
          "visit":{"hierarchyLevel":["x"],"probability":"0.9","topCandidate":{"placeID":42,
          "placeLocation":"geo:-23.5617,-46.6917","probability":0.9,"semanticType":7}}}]
        """
    let visit = try read(text).visits.first
    #expect(visit?.placeID == nil)
    #expect(visit?.kind == .other)
    #expect(visit?.probability == 0.9)
    #expect(visit?.position == GeoPosition(latitude: -23.5617, longitude: -46.6917))
}

@Test func unknownSegmentsAreIgnored() throws {
    let text = "[" + visit() + ",{\"startTime\":\"2026-03-02T09:00:00Z\",\"timelineMemory\":{}},{},42]"
    let counts = try read(text).counts
    #expect(counts.segments == 4)
    #expect(counts.visits == 1)
}

@Test func overlappingFilesDeduplicate() throws {
    func v(_ n: Int) -> String {
        visit("2026-03-0\(n)T09:00:00Z", "2026-03-0\(n)T10:30:00Z")
    }
    let read = try read("[" + v(1) + "," + v(2) + "]", "[" + v(2) + "," + v(3) + "]")
    #expect(read.counts.kept == 3)
    #expect(read.counts.duplicates == 1)
    #expect(read.counts.files == 2)
}

@Test func notATimelineIsRefused() throws {
    let files = TempFiles()
    defer { files.remove() }
    let good = files.write("[" + visit() + "]")
    let missing = files.folder.appendingPathComponent("missing.json")
    for second in [files.write("{\"a\":1}"), files.write("\"text\""), files.write("not json"), missing] {
        #expect(throws: TimelineError.unreadableFile(index: 2)) {
            try TimelineReader.read(files: [good, second])
        }
    }
}

@Test func noKeptVisitIsRefused() throws {
    #expect(throws: TimelineError.noVisits) { try read(iPhone.replacingOccurrences(of: "\"visit\"", with: "\"other\"")) }
}

@Test func keptVisitsAreSorted() throws {
    let text =
        "[" + visit("2026-03-03T09:00:00Z", "2026-03-03T10:30:00Z") + ","
        + visit("2026-03-02T09:00:00Z", "2026-03-02T11:30:00Z") + ","
        + visit("2026-03-02T09:00:00Z", "2026-03-02T10:30:00Z") + "]"
    let visits = try read(text).visits
    #expect(visits.map(\.start) == visits.map(\.start).sorted())
    #expect(visits[0].end < visits[1].end)
    #expect(visits[2].start == date("2026-03-03T09:00:00Z"))
}

@Test func distanceIsHaversine() {
    let a = GeoPosition(latitude: 0, longitude: 0)
    #expect(abs(a.meters(to: GeoPosition(latitude: 1, longitude: 0)) - 111_195.08) < 0.01)
    let p = GeoPosition(latitude: -23.5617, longitude: -46.6917)
    #expect(abs(p.meters(to: p.moved(northMeters: 149)) - 149) < 0.001)
}

@Test func countsLine() {
    let counts = TimelineCounts(
        files: 2, segments: 50, visits: 20, unreadable: 1, duplicates: 2, short: 3, unlikely: 4, kept: 10)
    #expect(
        counts.line
            == "Timeline: 2 files, 20 visits; kept 10 (duplicates 2, under 20 min 3, probability under 0.5 4, unreadable 1)."
    )
}
