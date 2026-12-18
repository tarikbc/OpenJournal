import Foundation
import Testing

@testable import OpenJournalCore

/// Prints how long a journal of 1,000 entries takes to pull, load and save (the Apple Journal import is about 850).
/// It asserts only that the work was done, not the times: they depend on the machine and the build.
@MainActor
struct LargeJournalTimingTests {
    @Test func thousandEntryTimings() async throws {
        let count = 1_000
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LargeJournalTimingTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lab = Lab(root: root)
        let body = String(repeating: "A day of about a thousand characters of journal text. ", count: 18)
        for n in 0..<count {
            let id = UUID()
            let entry = Entry(
                id: id, day: Self.day(n), timeZone: "Europe/London",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(n) * 3_600),
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(n) * 3_600), body: "\(n) \(body)")
            let blob = try EntryCipher.seal(.entry(entry), id: id, revision: 1, key: lab.key)
            _ = try await lab.server.putEntry(id: id, revision: 1, blob: blob)
        }
        let device = try lab.device()
        let clock = ContinuousClock()

        var report: SyncReport?
        let sync = try await clock.measure { report = try await device.engine.sync(key: lab.key) }
        #expect(report?.pulled == count)

        let reopen = try clock.measure { _ = try LocalStore(directory: device.dir) }

        let repository = JournalRepository(store: device.store, engine: device.engine, key: lab.key)
        let load = try await clock.measure { try await repository.load() }
        #expect(repository.entries.count == count)

        let saves = 20
        let save = try await clock.measure {
            for n in 0..<saves {
                let shown = repository.entries[n * 7]
                var edited = shown
                edited.body += " edited"
                _ = try await repository.save(edited, original: shown)
            }
        }
        #expect(repository.entries.count == count)
        #expect(repository.unsyncedIDs.count == saves)

        print(
            "OpenJournal timing, \(count) entries: first sync \(Self.ms(sync)), reopen store \(Self.ms(reopen)),"
                + " load \(Self.ms(load)), save \(Self.ms(save / saves)) each (\(saves) saves)")
    }

    private static func day(_ n: Int) -> String {
        let date = Date(timeIntervalSince1970: 1_600_000_000 + Double(n) * 86_400)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    private static func ms(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        return String(format: "%.1f ms", Double(seconds) * 1_000 + Double(attoseconds) / 1e15)
    }
}
