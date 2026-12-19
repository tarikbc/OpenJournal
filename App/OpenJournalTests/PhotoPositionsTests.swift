import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// Photo positions: where Immich says the photos of the entries with no place were taken, read once per journal day,
/// at most 4 reads at a time, kept in memory only, and dropped by `clear()` (the lock).
@MainActor
struct PhotoPositionsTests {
    private let Q = north(P, 10_000)
    private let R = north(P, 20_000)

    private func asset(_ n: Int, on day: String = "2026-12-01", point: GeoPoint? = nil, trashed: Bool = false)
        -> ImmichAsset
    {
        ImmichFixtures.asset(n, on: day, point: point, trashed: trashed)
    }

    @Test func readsByDayThenById() async {
        let entries = [
            mapEntry("2026-12-01", photos: [1, 2]),
            mapEntry("2026-12-01", photos: [3]),
            mapEntry("2026-12-02", photos: [4]),
            // A place of its own: its photo is never read.
            mapEntry("2026-12-01", photos: [5], places: [Place(name: "Casa", latitude: -23.56, longitude: -46.69, source: .search)]),
            // Two photos on a day: read one by one, not with a day search.
            mapEntry("2026-12-03", photos: [6, 7]),
        ]
        let source = FakePositionSource(
            days: [
                // Asset 9 was taken that day too, but no entry links it.
                "2026-12-01": [asset(1, point: P), asset(3), asset(9, point: R)],
                "2026-12-02": [],
                "2026-12-03": [asset(6, on: "2026-12-03", point: R), asset(7, on: "2026-12-03", point: R)],
            ],
            assets: [asset(2, point: Q), asset(6, on: "2026-12-03", point: R), asset(7, on: "2026-12-03")])
        let positions = PhotoPositions(source: source)
        #expect(positions.state == .idle)

        await positions.load(entries)

        // Three photos on 12-01: one day search; asset 2 is not in its answer, so it is read by id.
        #expect(Set(source.dayCalls) == ["2026-12-01"])
        #expect(Set(source.idCalls) == [aid(2), aid(4), aid(6), aid(7)])
        #expect(source.idCalls.count == 4)
        #expect(positions.positions == [aid(1): P, aid(2): Q, aid(6): R])
        #expect(positions.state == .finished)
        #expect(!source.idCalls.contains(aid(5)))
    }

    @Test func progressCountsEntries() async {
        let first = TestGate()
        let second = TestGate()
        let entries = [
            mapEntry("2026-12-01", photos: [1, 2]),
            mapEntry("2026-12-01", photos: [3]),
            mapEntry("2026-12-02", photos: [4]),
            // Nothing to read: no photo, or a place.
            mapEntry("2026-12-03"),
            mapEntry("2026-12-03", photos: [5], places: [Place(name: "Casa", latitude: -23.56, longitude: -46.69, source: .search)]),
        ]
        let source = FakePositionSource(
            days: ["2026-12-01": [asset(1, point: P), asset(2, point: Q), asset(3)]],
            assets: [asset(4, on: "2026-12-02", point: R)],
            gates: ["2026-12-01": first, aid(4): second])
        let positions = PhotoPositions(source: source)

        #expect(!positions.isReading)
        let load = Task { await positions.load(entries) }
        #expect(await eventually { source.dayCalls.count == 1 && source.idCalls.count == 1 })
        #expect(positions.state == .loading(done: 0, total: 3))
        #expect(positions.isReading)

        // The day with two entries ends: two of three. Its points wait for the end (fewer than 20 entries).
        first.open()
        #expect(await eventually { positions.state == .loading(done: 2, total: 3) })
        #expect(positions.positions.isEmpty)

        second.open()
        await load.value
        #expect(positions.state == .finished)
        #expect(!positions.isReading)
        #expect(positions.positions == [aid(1): P, aid(2): Q, aid(4): R])
    }

    @Test func publishesEveryTwentyEntries() async {
        let days = (0..<25).map { CalendarDay("2026-11-01")!.adding(days: $0).text }
        let entries = days.enumerated().map { mapEntry($0.element, photos: [$0.offset + 1]) }
        let gate = TestGate()
        let source = FakePositionSource(
            assets: (1...25).map { asset($0, on: days[$0 - 1], point: north(P, Double($0))) }, gates: [aid(22): gate])
        let positions = PhotoPositions(source: source, maxConcurrentReads: 1)

        let load = Task { await positions.load(entries) }
        #expect(await eventually { positions.state == .loading(done: 21, total: 25) })
        // Twenty entries went to the map at once; the 21st waits for the next twenty or the end.
        #expect(positions.positions.count == 20)

        gate.open()
        await load.value
        #expect(positions.positions.count == 25)
    }

    @Test func secondLoadReadsNothingNew() async throws {
        let gate = TestGate()
        var entries = [mapEntry("2026-12-01", photos: [1, 2, 3])]
        let source = FakePositionSource(
            days: [
                "2026-12-01": [asset(1, point: P), asset(2), asset(3)],
                "2026-12-02": [asset(4, on: "2026-12-02", point: Q), asset(5, on: "2026-12-02"), asset(6, on: "2026-12-02")],
            ],
            assets: [asset(7, point: R)], gate: gate)
        let positions = PhotoPositions(source: source)

        // Two loads at once (the Places page and an entry): the second waits for the first and reads nothing new.
        let first = Task { [entries] in await positions.load(entries) }
        #expect(await eventually { source.dayCalls.count == 1 })
        let second = Task { [entries] in await positions.load(entries) }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        await first.value
        await second.value
        await positions.load(entries)
        #expect(source.dayCalls == ["2026-12-01"])
        #expect(source.idCalls.isEmpty)
        #expect(positions.state == .finished)

        // An entry added later: only its day is read.
        entries.append(mapEntry("2026-12-02", photos: [4, 5, 6]))
        await positions.load(entries)
        #expect(source.dayCalls == ["2026-12-01", "2026-12-02"])
        #expect(source.idCalls.isEmpty)

        // A new photo on a day already read: only that photo.
        entries.append(mapEntry("2026-12-01", photos: [1, 7]))
        await positions.load(entries)
        #expect(source.dayCalls == ["2026-12-01", "2026-12-02"])
        #expect(source.idCalls == [aid(7)])
        #expect(positions.positions == [aid(1): P, aid(4): Q, aid(7): R])
        #expect(positions.state == .finished)
    }

    @Test func trashedAndInvalidIdsHaveNoPosition() async {
        var entry = mapEntry("2026-12-01", photos: [1, 2])
        entry.media.insert(MediaRef(link: .immich(assetId: "not-a-uuid"), type: .photo), at: 1)
        entry.media.append(MediaRef(link: .immich(assetId: aid(3)), type: .photo))
        let source = FakePositionSource(
            days: ["2026-12-01": [asset(1, point: P, trashed: true), asset(2, point: Q)]],
            assets: [asset(3, point: R, trashed: true)])
        let positions = PhotoPositions(source: source)

        await positions.load([entry])
        #expect(positions.positions == [aid(2): Q])
        #expect(source.dayCalls == ["2026-12-01"])
        #expect(source.idCalls == [aid(3)])
        #expect(positions.state == .finished)

        // An entry whose only link is not an asset id: nothing to read, nothing sent.
        var other = mapEntry("2026-12-05")
        other.media = [MediaRef(link: .immich(assetId: "not-a-uuid"), type: .photo)]
        await positions.load([other])
        #expect(source.dayCalls == ["2026-12-01"])
        #expect(source.idCalls == [aid(3)])
        #expect(positions.state == .finished)
    }

    @Test func unavailableWhenImmichFails() async {
        let casa = Place(name: "Casa", latitude: R.latitude, longitude: R.longitude, source: .search)
        let entries = [
            mapEntry("2026-12-01", photos: [1, 2, 3]),
            mapEntry("2026-12-02", photos: [4]),
            mapEntry("2026-12-02", photos: [5], places: [casa]),
        ]
        let day = ["2026-12-01": [asset(1, point: P), asset(2), asset(3)]]
        let single = [asset(4, on: "2026-12-02", point: Q)]
        // Offline, a refused key, a broken answer: the load ends at the first error and starts no other read.
        let failures: [any Error] = [
            URLError(.notConnectedToInternet), ImmichError.unauthorized, ImmichError.forbidden,
            ImmichError.invalidResponse,
        ]
        for failure in failures {
            let source = FakePositionSource(days: day, assets: single, failure: failure)
            let positions = PhotoPositions(source: source, maxConcurrentReads: 1)
            await positions.load(entries)
            #expect(positions.state == .unavailable, "\(failure)")
            #expect(positions.positions.isEmpty)
            #expect(source.dayCalls == ["2026-12-01"])
            #expect(source.idCalls.isEmpty)
            // The map still has the entry's own place.
            let pins = JournalMap.pins(for: entries, positions: positions.positions, year: nil)
            #expect(pins.map(\.name) == ["Casa"])
        }

        // Back online: the next load reads the same photos again.
        let source = FakePositionSource(days: day, assets: single, failure: URLError(.notConnectedToInternet))
        let positions = PhotoPositions(source: source)
        await positions.load(entries)
        #expect(positions.state == .unavailable)
        source.failure = nil
        await positions.load(entries)
        #expect(positions.state == .finished)
        #expect(positions.positions == [aid(1): P, aid(4): Q])
    }

    /// After a failed read, a load with nothing left to read (an entry whose photos were all read before) keeps the
    /// Immich line: the photos that failed are still not read.
    @Test func nothingToReadKeepsUnavailable() async {
        let read = mapEntry("2026-12-01", photos: [1])
        let failing = mapEntry("2026-12-02", photos: [2])
        let source = FakePositionSource(
            assets: [asset(1, point: P), asset(2, on: "2026-12-02", point: Q)])
        let positions = PhotoPositions(source: source)
        await positions.load([read])
        #expect(positions.state == .finished)

        source.failure = URLError(.notConnectedToInternet)
        await positions.load([read, failing])
        #expect(positions.state == .unavailable)

        await positions.load([read])
        #expect(positions.state == .unavailable)
        await positions.load([mapEntry("2026-12-03")])
        #expect(positions.state == .unavailable)

        // Without an earlier failure, nothing to read is a finished load.
        let fresh = PhotoPositions(source: FakePositionSource())
        await fresh.load([mapEntry("2026-12-03")])
        #expect(fresh.state == .finished)
    }

    @Test func noSourceMeansUnavailable() async {
        let positions = PhotoPositions(source: nil)
        await positions.load([mapEntry("2026-12-01", photos: [1, 2, 3])])
        #expect(positions.state == .unavailable)
        #expect(positions.positions.isEmpty)
    }

    @Test func clearDropsPositionsAndStopsLoad() async {
        let gate = TestGate()
        // The gated answer is already on its way when clear() runs: it must store nothing.
        let source = FakePositionSource(
            assets: [
                asset(1, point: P), asset(2, on: "2026-12-02", point: Q), asset(3, on: "2026-12-03", point: R),
            ],
            gates: [aid(2): gate], answersWhenCancelled: true)
        let positions = PhotoPositions(source: source, maxConcurrentReads: 1)
        await positions.load([mapEntry("2026-12-01", photos: [1])])
        #expect(positions.positions == [aid(1): P])

        let load = Task {
            await positions.load([mapEntry("2026-12-02", photos: [2]), mapEntry("2026-12-03", photos: [3])])
        }
        #expect(await eventually { source.idCalls == [aid(1), aid(2)] })
        positions.clear()
        #expect(positions.positions.isEmpty)
        #expect(positions.state == .idle)

        gate.open()
        await load.value
        // The read that ended after clear() stored nothing, and no read started after it.
        #expect(positions.positions.isEmpty)
        #expect(positions.state == .idle)
        #expect(source.idCalls == [aid(1), aid(2)])
    }

    /// The lock stops a day's single reads part way: the read in flight ends as cancelled, and no other GET goes out
    /// with the key.
    @Test func clearCancelsSingleReads() async {
        let gate = TestGate()
        let source = FakePositionSource(
            assets: [asset(1, point: P), asset(2, point: Q)], gates: [aid(1): gate], answersWhenCancelled: false)
        let positions = PhotoPositions(source: source)

        // Two photos on a day: read one by one.
        let load = Task { await positions.load([mapEntry("2026-12-01", photos: [1, 2])]) }
        #expect(await eventually { source.idCalls == [aid(1)] })
        positions.clear()
        gate.open()
        await load.value
        #expect(source.idCalls == [aid(1)])
        #expect(source.dayCalls.isEmpty)
        #expect(positions.positions.isEmpty)
        #expect(positions.state == .idle)
    }

    /// `clear()` is final: a page that still holds the store after the lock reads nothing from Immich with it.
    @Test func clearedStoreNeverReadsAgain() async {
        let third = [asset(3, on: "2026-12-03", point: R), asset(4, on: "2026-12-03"), asset(5, on: "2026-12-03")]
        let source = FakePositionSource(
            days: ["2026-12-03": third], assets: [asset(1, point: P), asset(2, on: "2026-12-02", point: Q)])
        let positions = PhotoPositions(source: source)
        await positions.load([mapEntry("2026-12-01", photos: [1])])
        #expect(positions.positions == [aid(1): P])

        positions.clear()
        await positions.load([mapEntry("2026-12-02", photos: [2]), mapEntry("2026-12-03", photos: [3, 4, 5])])
        #expect(source.idCalls == [aid(1)])
        #expect(source.dayCalls.isEmpty)
        #expect(positions.positions.isEmpty)
        #expect(positions.state == .idle)

        // The photo read before the lock is not read again either, and nothing comes back.
        await positions.load([mapEntry("2026-12-01", photos: [1])])
        #expect(source.idCalls == [aid(1)])
        #expect(positions.positions.isEmpty)
        #expect(positions.state == .idle)
    }

    /// Days with one or two photos read them one by one: across days, still at most 4 reads at a time.
    @Test func singleReadsKeepTheReadLimit() async {
        let days = (0..<40).map { CalendarDay("2026-09-01")!.adding(days: $0).text }
        var entries: [Entry] = []
        var assets: [ImmichAsset] = []
        var next = 1
        for (index, day) in days.enumerated() {
            let numbers = Array(next..<(next + index % 2 + 1))
            next += numbers.count
            entries.append(mapEntry(day, photos: numbers))
            assets += numbers.map { asset($0, on: day, point: north(P, Double($0))) }
        }
        let source = FakePositionSource(assets: assets)
        let positions = PhotoPositions(source: source)

        await positions.load(entries)
        #expect(source.dayCalls.isEmpty)
        #expect(source.idCalls.count == 60)
        #expect(source.mostInFlight <= 4)
        #expect(source.mostInFlight > 1)
        #expect(positions.positions.count == 60)
        #expect(positions.state == .finished)
    }

    /// SwiftUI cancels the Places page's task when an entry is pushed: what was read shows, the rest is read next time.
    @Test func cancelKeepsWhatWasRead() async {
        let gate = TestGate()
        let entries = [
            mapEntry("2026-12-01", photos: [1, 2, 3]),
            mapEntry("2026-12-02", photos: [4, 5, 6]),
            mapEntry("2026-12-03", photos: [7, 8, 9]),
        ]
        let source = FakePositionSource(
            days: [
                "2026-12-01": [asset(1, point: P), asset(2), asset(3)],
                "2026-12-02": [asset(4, on: "2026-12-02", point: Q), asset(5, on: "2026-12-02"), asset(6, on: "2026-12-02")],
                "2026-12-03": [asset(7, on: "2026-12-03", point: R), asset(8, on: "2026-12-03"), asset(9, on: "2026-12-03")],
            ],
            gates: ["2026-12-02": gate])
        let positions = PhotoPositions(source: source, maxConcurrentReads: 1)

        let load = Task { await positions.load(entries) }
        #expect(await eventually { source.dayCalls == ["2026-12-01", "2026-12-02"] })
        load.cancel()
        gate.open()
        await load.value
        // The day read before the cancel shows; the cancelled read is no error.
        #expect(positions.positions == [aid(1): P])
        #expect(positions.state == .idle)
        #expect(source.dayCalls == ["2026-12-01", "2026-12-02"])

        // The next load reads only the days the cancelled one did not finish.
        await positions.load(entries)
        #expect(source.dayCalls == ["2026-12-01", "2026-12-02", "2026-12-02", "2026-12-03"])
        #expect(positions.positions == [aid(1): P, aid(4): Q, aid(7): R])
        #expect(positions.state == .finished)
    }

    @Test func largeJournalReadsOncePerDay() async {
        // 850 entries on 400 days (2 or 3 a day), 3,000 photos (3 or 4 an entry), each photo in its day's answer.
        let days = (0..<400).map { CalendarDay("2025-06-01")!.adding(days: $0).text }
        var photos = [[Int]](repeating: [], count: 850)
        for n in 1...3_000 { photos[(n - 1) % 850].append(n) }
        var answers: [String: [ImmichAsset]] = [:]
        var entries: [Entry] = []
        for (index, numbers) in photos.enumerated() {
            let day = days[index % 400]
            entries.append(mapEntry(day, photos: numbers))
            answers[day, default: []] += numbers.map { asset($0, on: day, point: north(P, Double($0))) }
        }
        let source = FakePositionSource(days: answers)
        let positions = PhotoPositions(source: source)

        let start = ContinuousClock.now
        await positions.load(entries)
        print("PhotoPositions: 850 entries, 3,000 photos, 400 days read in \(ContinuousClock.now - start)")

        #expect(source.dayCalls.count == 400)
        #expect(Set(source.dayCalls).count == 400)
        #expect(source.idCalls.isEmpty)
        #expect(source.mostInFlight <= 4)
        #expect(source.mostInFlight > 1)
        #expect(positions.positions.count == 3_000)
        #expect(positions.state == .finished)
    }
}
