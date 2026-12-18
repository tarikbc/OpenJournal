import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore
import Synchronization
import Testing

@testable import TimelinePlaces

// Copied from Tests/JournalImportTests/ImportE2ETests.swift (ImportE2E: loopbackURL, checkedURL,
// isEnabled, invite(), session, recovery, journal(invite:), storeAsApp, serverCopies); keep in step.
// Here each takes the test server: `.main` for the round trip, `.real` for the real-data test.
/// The local OpenJournal servers that `scripts/e2e.sh places` starts, and a journal on each. Every
/// invite comes from the server's own `openjournal invite`, through the invite command of that
/// server, when a test needs one.
///
/// The addresses must be http addresses on this Mac (127.0.0.1, localhost or ::1): the real-data
/// test sends the places of the real Timeline, so any other address fails with a fixed message
/// before any request and before the invite command runs.
enum PlacesE2E {
    /// A test server of `scripts/e2e.sh places`: the round trip's (`OJ_E2E_URL`), or the second,
    /// fresh one of the real-data test (`OJ_E2E_URL_REAL`), so the two journals never mix.
    enum Server: Sendable {
        case main, real

        var urlVariable: String { self == .main ? "OJ_E2E_URL" : "OJ_E2E_URL_REAL" }
        var inviteVariable: String { self == .main ? "OJ_E2E_INVITE_CMD" : "OJ_E2E_INVITE_CMD_REAL" }
        var notLoopback: String {
            "\(urlVariable) must be http://127.0.0.1, http://localhost or http://[::1] (a test server on this Mac)"
        }
    }

    static let appDeviceName = "places-e2e-app"

    /// The address when it is http to a loopback host, else nil.
    static func loopbackURL(_ text: String?) -> URL? {
        guard let text, let url = URL(string: text), url.scheme?.lowercased() == "http",
            url.user == nil, url.password == nil, let host = url.host?.lowercased()
        else { return nil }
        return ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) ? url : nil
    }

    /// The address of `server`, checked: throws a fixed message when it is not set or not a
    /// loopback address.
    static func checkedURL(_ server: Server = .main) throws -> URL {
        guard let url = loopbackURL(ProcessInfo.processInfo.environment[server.urlVariable]) else {
            throw Failed(description: server.notLoopback)
        }
        return url
    }

    static var isEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["OJ_E2E_URL"] != nil && env["OJ_E2E_INVITE_CMD"] != nil
    }

    /// The real-data test runs only on its own server (`scripts/e2e.sh places` starts it when
    /// `OJ_REAL_TIMELINE` is set): never in the journal of the round trip.
    static var isRealEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return RealTimeline.isEnabled && env["OJ_E2E_URL_REAL"]?.isEmpty == false
            && env["OJ_E2E_INVITE_CMD_REAL"]?.isEmpty == false
    }

    /// The recovery key of the journals on the test servers, for this test process only: the first
    /// `journal(invite:)` of a server makes its keyring with it, later ones unwrap that keyring.
    static let recovery = RecoveryKey.generate()

    /// No cache and no cookies: nothing of the test journal stays on disk.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    struct Failed: Error, CustomStringConvertible {
        let description: String
    }

    /// A device of the journal (as the app would be) and the journal key.
    struct Journal {
        let client: OpenJournalClient
        let key: JournalKey
    }

    /// A new single-use invite of `server` (`e2e.sh invite <work dir>`).
    static func invite(_ server: Server = .main) async throws -> String {
        _ = try checkedURL(server)
        guard let command = ProcessInfo.processInfo.environment[server.inviteVariable], !command.isEmpty else {
            throw Failed(description: "\(server.inviteVariable) is not set")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        let output = Pipe()
        process.standardOutput = output
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: error)
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let code = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard status == 0, !code.isEmpty, !code.contains("\n") else {
            throw Failed(description: "the invite command exited with status \(status)")
        }
        return code
    }

    /// Pairs a device of the app with `invite`, and makes the keyring with `recovery` when the
    /// server has none.
    static func journal(invite: String, server: Server = .main) async throws -> Journal {
        let url = try checkedURL(server)
        let pair = try await OpenJournalClient(baseURL: url, token: nil, session: session)
            .pair(code: invite, deviceName: appDeviceName)
        let client = OpenJournalClient(baseURL: url, token: pair.token, session: session)
        if let keyring = try await client.keyring() {
            return Journal(client: client, key: try keyring.unwrap(with: recovery))
        }
        let key = JournalKey.generate()
        try await client.createKeyring(try Keyring.wrap(key, with: recovery))
        return Journal(client: client, key: key)
    }

    /// Stores `payload` as the app would: sealed with the journal key, at `revision`.
    static func storeAsApp(_ journal: Journal, _ payload: EntryPayload, id: UUID, revision: UInt64) async throws {
        _ = try await journal.client.putEntry(
            id: id, revision: revision,
            blob: try EntryCipher.seal(payload, id: id, revision: revision, key: journal.key))
    }

    /// The latest server version of each of `ids`, opened with the journal key (nil: does not open).
    static func serverCopies(_ journal: Journal, ids: Set<UUID>) async throws
        -> [UUID: (revision: UInt64, payload: EntryPayload?)]
    {
        var latest: [UUID: Change] = [:]
        for change in try await journal.client.allChanges(since: 0).changes where ids.contains(change.id) {
            if let kept = latest[change.id], kept.seq >= change.seq { continue }
            latest[change.id] = change
        }
        return latest.mapValues { change in
            (
                change.revision,
                try? EntryCipher.open(change.blob, id: change.id, revision: change.revision, key: journal.key)
            )
        }
    }

    /// Every id the server's feed holds (entries, deletions, conflict copies).
    static func serverIDs(_ journal: Journal) async throws -> Set<UUID> {
        Set(try await journal.client.allChanges(since: 0).changes.map(\.id))
    }

    /// The journal day of `visit` (ruling P17): the day whose 05:00 → 05:00 window in `timeZone`
    /// (`PlacePlanner.dayWindow`) holds the middle of the visit. No hour arithmetic, so a
    /// daylight-saving day is right too.
    static func journalDay(of visit: TimelineVisit, timeZone: String = "America/Sao_Paulo") -> String? {
        guard let zone = TimeZone(identifier: timeZone) else { return nil }
        let middle = visit.start.addingTimeInterval(visit.end.timeIntervalSince(visit.start) / 2)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = zone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        guard let dayBefore = calendar.date(byAdding: .day, value: -1, to: middle) else { return nil }
        // The middle's own date, or (before 05:00) the date before.
        for day in [formatter.string(from: middle), formatter.string(from: dayBefore)] {
            if let window = PlacePlanner.dayWindow(day: day, timeZone: timeZone), window.start <= middle,
                middle < window.end
            {
                return day
            }
        }
        return nil
    }

    /// What the runner did outside the process, besides the local server.
    final class Log: Sendable {
        private struct State {
            var lines: [String] = []
            var prompts: [String] = []
            var otherServers = 0
            var pairs = 0
            var puts = 0
        }
        private let state = Mutex(State())

        var lines: [String] { state.withLock { $0.lines } }
        var prompts: [String] { state.withLock { $0.prompts } }
        /// `connect` calls for a server that is not the test server (they get a fake server).
        var otherServers: Int { state.withLock { $0.otherServers } }
        /// `pair` calls on the test server.
        var pairs: Int { state.withLock { $0.pairs } }
        /// `putEntry` calls on the test server.
        var puts: Int { state.withLock { $0.puts } }

        func say(_ line: String) { state.withLock { $0.lines.append(line) } }
        func prompt(_ prompt: String) { state.withLock { $0.prompts.append(prompt) } }
        func otherServer() { state.withLock { $0.otherServers += 1 } }
        func pair() { state.withLock { $0.pairs += 1 } }
        func put() { state.withLock { $0.puts += 1 } }
    }

    /// The client of the test server, with each `pair` and `putEntry` call logged.
    struct LoggedServer: PlacesServer {
        let base: OpenJournalClient
        let log: Log

        func pair(code: String, deviceName: String) async throws -> PairResult {
            log.pair()
            return try await base.pair(code: code, deviceName: deviceName)
        }

        func keyring() async throws -> Keyring? { try await base.keyring() }

        func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
            -> (changes: [Change], cursor: Int64, feedId: String)
        {
            try await base.allChanges(since: since, beforeNextPage: beforeNextPage)
        }

        func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
            -> (pages: [ChangesPage], feedId: String)
        {
            try await base.changePages(since: since, beforeNextPage: beforeNextPage)
        }

        func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
            log.put()
            return try await base.putEntry(id: id, revision: revision, blob: blob)
        }
    }

    /// The runner's dependencies for `server`: the Keychain in memory, logged clients of that
    /// server only (any other address gets a fake server with no journal), the recovery key typed
    /// at the hidden prompt, a fake Apple geocoder and clock, and a work folder in `workRoot`.
    static func dependencies(
        _ server: Server, secrets: MemorySecretStore, geocoder: FakeGeocoder, clock: FakeClock, workRoot: URL,
        log: Log
    ) -> PlacesDependencies {
        PlacesDependencies(
            secrets: secrets,
            connect: { address, token in
                guard let url = try? checkedURL(server), MatchOptions.serverKey(address) == MatchOptions.serverKey(url)
                else {
                    log.otherServer()
                    return FakePlacesServer()
                }
                return LoggedServer(base: OpenJournalClient(baseURL: url, token: token, session: session), log: log)
            },
            readSecret: { prompt in
                log.prompt(prompt)
                guard prompt == PlacesRunner.recoveryPrompt else { throw Failed(description: "unexpected prompt") }
                return recovery.displayText
            },
            say: { log.say($0) },
            geocoder: geocoder, clock: clock.clock,
            workFolder: workRoot.appendingPathComponent("openjournal-places", isDirectory: true))
    }

    /// The count lines of a run, as the runner says them.
    static func countLines(_ summary: PlacesSummary) -> [String] {
        [summary.timeline.line] + summary.plan.lines + [summary.naming?.line, summary.edits?.line].compactMap { $0 }
    }
}

private func storedEntry(_ copy: (revision: UInt64, payload: EntryPayload?)?) -> Entry? {
    guard case .entry(let entry)? = copy?.payload else { return nil }
    return entry
}

// MARK: The round trip's journal and Timeline (São Paulo)

/// The journal's own place "Padaria" (entry A).
private let p = GeoPosition(latitude: -23.5617, longitude: -46.6917)
/// A visit 100 m north of P: it takes the journal's name.
private let pNorth = p.moved(northMeters: 100)
/// Home: Apple has no name here.
private let h = GeoPosition(latitude: -23.60, longitude: -46.70)
/// Apple names it "Praça", address "Centro".
private let q = GeoPosition(latitude: -23.55, longitude: -46.63)
/// The place of a 10-minute visit (too short to count).
private let r = GeoPosition(latitude: -23.58, longitude: -46.66)

/// One visit segment as iPhone JSON.
private func visitSegment(_ start: String, _ end: String, at position: GeoPosition, semanticType: String = "UNKNOWN")
    -> String
{
    """
    {"startTime":"\(start)","endTime":"\(end)","visit":{"hierarchyLevel":"0","probability":"0.900000",
    "topCandidate":{"placeID":"ChIJ-e2e","placeLocation":"geo:\(position.latitude),\(position.longitude)",
    "probability":"0.900000","semanticType":"\(semanticType)"}}}
    """
}

private let qVisit = visitSegment("2026-03-03T10:00:00.000-03:00", "2026-03-03T11:00:00.000-03:00", at: q)

/// File 1: on 2 March near P and at home, on 3 March at Q; one activity.
private let timelineFile1 =
    "["
    + [
        visitSegment("2026-03-02T09:00:00.000-03:00", "2026-03-02T10:00:00.000-03:00", at: pNorth),
        """
        {"startTime":"2026-03-02T10:00:00.000-03:00","endTime":"2026-03-02T10:30:00.000-03:00",
        "activity":{"start":"geo:-23.5608,-46.6917","end":"geo:-23.6,-46.7","topCandidate":{"type":"walking"}}}
        """,
        visitSegment("2026-03-02T12:00:00.000-03:00", "2026-03-02T18:00:00.000-03:00", at: h, semanticType: "HOME"),
        qVisit,
    ].joined(separator: ",") + "]"

/// File 2: the Q visit again (a duplicate) and a 10-minute visit on 9 March.
private let timelineFile2 =
    "["
    + [qVisit, visitSegment("2026-03-09T14:00:00.000-03:00", "2026-03-09T14:10:00.000-03:00", at: r)]
    .joined(separator: ",") + "]"

/// The places command against the real Go server of `scripts/e2e.sh places`: each test has its own
/// fresh server (the round trip `OJ_E2E_URL`, the real-data test `OJ_E2E_URL_REAL`), and the tests
/// run one at a time. The geocoder is always a fake: nothing goes to Apple.
@Suite(.enabled(if: PlacesE2E.isEnabled), .serialized) @MainActor struct PlacesE2ETests {
    @Test(.timeLimit(.minutes(5))) func placesRoundTrip() async throws {
        let url = try PlacesE2E.checkedURL()
        let files = TempFiles()
        let workRoot = TempFiles()
        defer {
            files.remove()
            workRoot.remove()
        }
        let timelines = [files.write(timelineFile1), files.write(timelineFile2)]

        // The app's journal: A has a place; B, C and D have none.
        let journal = try await PlacesE2E.journal(invite: try await PlacesE2E.invite())
        var a = entry(
            day: "2026-03-01",
            places: [
                Place(name: "Padaria", address: "Pinheiros", latitude: p.latitude, longitude: p.longitude, source: .search)
            ], body: "Bread at the padaria.")
        a.title = "Sunday bread"
        var b = entry(day: "2026-03-02", body: "A walk, then home.")
        b.title = "Monday walk"
        var c = entry(day: "2026-03-03", body: "Lunch in the square.")
        c.title = "Tuesday square"
        var d = entry(day: "2026-03-09", body: "A short stop only.")
        d.title = "Short stop"
        for stored in [a, b, c, d] {
            try await PlacesE2E.storeAsApp(journal, .entry(stored), id: stored.id, revision: 1)
        }
        let ids: Set<UUID> = [a.id, b.id, c.id, d.id]

        let secrets = MemorySecretStore()
        let log = PlacesE2E.Log()
        let clock = FakeClock()
        let geocoder = FakeGeocoder([(q, PlaceName(name: "Praça", address: "Centro"))])
        let invite = try await PlacesE2E.invite()
        func run(_ arguments: [String]) async throws -> PlacesSummary {
            var all = ["places"]
            for file in timelines { all += ["--timeline", file.path] }
            all += ["--server", url.absoluteString] + arguments
            let dependencies = PlacesE2E.dependencies(
                .main, secrets: secrets, geocoder: geocoder, clock: clock, workRoot: workRoot.folder, log: log)
            return try await PlacesRunner(options: try PlacesOptions.parse(all), dependencies: dependencies).run()
        }

        // Dry run: pairs with the invite, unlocks with the recovery key, counts; changes nothing and
        // asks Apple nothing.
        let dry = try await run(["--invite", invite])
        #expect(
            dry.timeline
                == TimelineCounts(
                    files: 2, segments: 6, visits: 5, unreadable: 0, duplicates: 1, short: 1, unlikely: 0, kept: 3))
        #expect(
            dry.plan
                == PlanCounts(
                    entries: 4, unreadable: 0, withPlaces: 1, toChange: 2, noVisits: 1, badDayOrZone: 0, places: 3,
                    journalNames: 1, toName: 2))
        #expect(dry.naming == nil)
        #expect(dry.edits == nil)
        let dryCalls = await geocoder.calls
        #expect(dryCalls.isEmpty)
        #expect(log.lines.suffix(2) == [PlacesRunner.dryRunDone, PlacesRunner.tokenStays])
        #expect(log.pairs == 1)
        #expect(log.puts == 0)
        #expect(secrets.count == 1)
        let afterDry = try await PlacesE2E.serverCopies(journal, ids: ids)
        #expect(afterDry.mapValues { $0.revision } == [a.id: 1, b.id: 1, c.id: 1, d.id: 1])

        // Commit: the token from the Keychain; B and C get their places, A and D stay.
        let commit = try await run(["--commit"])
        #expect(commit.plan == dry.plan)
        #expect(commit.naming == NamingCounts(journal: 1, apple: 1, homeOrWork: 1, fallback: 0, lookups: 2))
        #expect(commit.edits == EditCounts(changed: 2, changedDuringRun: 0, conflict: 0, refused: 0, notSent: 0))
        // Newest day first: C (3 March) before B (2 March). P + 100 m takes the journal's name.
        let commitCalls = await geocoder.calls
        #expect(commitCalls == [q, h])
        #expect(log.lines.last == PlacesRunner.cleanUp)
        #expect(log.pairs == 1)
        #expect(log.puts == 2)

        let afterCommit = try await PlacesE2E.serverCopies(journal, ids: ids)
        #expect(afterCommit.mapValues { $0.revision } == [a.id: 1, b.id: 2, c.id: 2, d.id: 1])
        #expect(storedEntry(afterCommit[a.id]) == a)
        #expect(storedEntry(afterCommit[d.id]) == d)
        let newB = try #require(storedEntry(afterCommit[b.id]))
        #expect(
            newB.places == [
                Place(
                    name: "Padaria", address: "Pinheiros", latitude: pNorth.latitude, longitude: pNorth.longitude,
                    source: .migration),
                Place(name: "Home", address: nil, latitude: h.latitude, longitude: h.longitude, source: .migration),
            ])
        let newC = try #require(storedEntry(afterCommit[c.id]))
        #expect(
            newC.places == [
                Place(name: "Praça", address: "Centro", latitude: q.latitude, longitude: q.longitude, source: .migration)
            ])
        // Only `places` and `updatedAt` changed.
        for (before, after) in [(b, newB), (c, newC)] {
            var expected = before
            expected.places = after.places
            expected.updatedAt = after.updatedAt
            #expect(after == expected)
            #expect(after.updatedAt >= before.updatedAt)
        }
        // No conflict copy, nothing else written.
        let idsAfterCommit = try await PlacesE2E.serverIDs(journal)
        #expect(idsAfterCommit == ids)

        // Rerun: every entry has places or no visit; nothing to name, nothing sent.
        let rerun = try await run(["--commit"])
        #expect(
            rerun.plan
                == PlanCounts(
                    entries: 4, unreadable: 0, withPlaces: 3, toChange: 0, noVisits: 1, badDayOrZone: 0, places: 0,
                    journalNames: 0, toName: 0))
        #expect(rerun.naming == nil)
        #expect(rerun.edits == nil)
        #expect(log.pairs == 1)
        #expect(log.puts == 2)
        let rerunCalls = await geocoder.calls
        #expect(rerunCalls == [q, h])
        #expect(log.lines.last == PlacesRunner.cleanUp)
        let afterRerun = try await PlacesE2E.serverCopies(journal, ids: ids)
        #expect(afterRerun.mapValues { $0.revision } == [a.id: 1, b.id: 2, c.id: 2, d.id: 1])
        let idsAfterRerun = try await PlacesE2E.serverIDs(journal)
        #expect(idsAfterRerun == ids)

        // Only the local server, one prompt per run, no private text on the console.
        #expect(log.otherServers == 0)
        #expect(log.prompts == Array(repeating: PlacesRunner.recoveryPrompt, count: 3))
        #expect(secrets.count == 1)
        let privateTexts = [
            invite, PlacesE2E.recovery.displayText, "Padaria", "Pinheiros", "Praça", "Centro", "Sunday bread",
            "Monday walk", "Tuesday square", "Short stop", "-23.", "-46.", url.host ?? "-",
        ]
        #expect(!log.lines.contains { line in privateTexts.contains { line.contains($0) } })
    }

    /// The real Timeline into the second throwaway server of `scripts/e2e.sh places`
    /// (`OJ_E2E_URL_REAL`: never the round trip's server, never the user's server). Runs only with
    /// `OJ_REAL_TIMELINE` set. The journal is up to 24 synthetic entries, one per journal day of
    /// visits spread over the Timeline; the geocoder is a fake that names every point "Named". It
    /// prints the runner's count lines only, and every failure is a fixed message or a number: no
    /// `try`, `#require` or `#expect` here may fail with a value that holds a path, a day or a
    /// position.
    @Test(.enabled(if: PlacesE2E.isRealEnabled), .timeLimit(.minutes(10)))
    func realTimelineIntoThrowawayServer() async {
        guard let url = try? PlacesE2E.checkedURL(.real) else {
            Issue.record(Comment(rawValue: "REAL " + PlacesE2E.Server.real.notLoopback))
            return
        }
        guard let mainURL = try? PlacesE2E.checkedURL(.main) else {
            Issue.record("REAL OJ_E2E_URL is not set: run scripts/e2e.sh places")
            return
        }
        // By port only: scripts/e2e.sh starts the second server on its own ports; the script, not
        // this check, keeps the real Timeline off other servers.
        guard mainURL.port != url.port else {
            Issue.record("REAL OJ_E2E_URL_REAL must be a second server, not the server of OJ_E2E_URL")
            return
        }
        let timelines = RealTimeline.files
        let read: TimelineRead
        do {
            read = try TimelineReader.read(files: timelines)
        } catch {
            Issue.record(Comment(rawValue: "REAL " + PlacesMessages.message(for: error)))
            return
        }

        // Up to 24 kept visits spread evenly; one entry per distinct journal day of them.
        let picks = min(24, read.visits.count)
        var days = Set<String>()
        for i in 0..<picks {
            guard let day = PlacesE2E.journalDay(of: read.visits[i * read.visits.count / picks]) else {
                Issue.record("REAL a visit has no journal day")
                return
            }
            days.insert(day)
        }
        let entries = days.sorted().map { entry(day: $0, body: "Real Timeline check.") }
        let ids = Set(entries.map(\.id))
        let entryCount = entries.count

        let journal: PlacesE2E.Journal
        let invite: String
        do {
            journal = try await PlacesE2E.journal(invite: try await PlacesE2E.invite(.real), server: .real)
        } catch {
            Issue.record("REAL the test journal cannot be set up (pair)")
            return
        }
        do {
            for stored in entries {
                try await PlacesE2E.storeAsApp(journal, .entry(stored), id: stored.id, revision: 1)
            }
        } catch {
            Issue.record("REAL the test journal cannot be set up (store)")
            return
        }
        do {
            invite = try await PlacesE2E.invite(.real)
        } catch {
            Issue.record("REAL the test journal cannot be set up (invite)")
            return
        }

        let workRoot = TempFiles()
        defer { workRoot.remove() }
        let secrets = MemorySecretStore()
        let log = PlacesE2E.Log()
        let clock = FakeClock()
        let geocoder = FakeGeocoder(defaultName: PlaceName(name: "Named"))
        func run(_ arguments: [String]) async -> PlacesSummary? {
            do {
                var all = ["places"]
                for file in timelines { all += ["--timeline", file.path] }
                all += ["--server", url.absoluteString, "--commit"] + arguments
                let dependencies = PlacesE2E.dependencies(
                    .real, secrets: secrets, geocoder: geocoder, clock: clock, workRoot: workRoot.folder, log: log)
                return try await PlacesRunner(options: try PlacesOptions.parse(all), dependencies: dependencies).run()
            } catch {
                Issue.record(Comment(rawValue: "REAL places stopped: " + PlacesMessages.message(for: error)))
                return nil
            }
        }

        // Run 1: pairs, names, and adds the places of every entry.
        guard let first = await run(["--invite", invite]) else { return }
        for line in PlacesE2E.countLines(first) { print("REAL places run 1: " + line) }
        let toChange = first.plan.toChange
        let noVisits = first.plan.noVisits
        let withPlaces = first.plan.withPlaces
        let changed = first.edits?.changed ?? -1
        let left = first.edits?.left ?? -1
        #expect(toChange == entryCount)
        #expect(noVisits == 0)
        #expect(withPlaces == 0)
        #expect(changed == entryCount)
        #expect(left == 0)

        guard let copies = try? await PlacesE2E.serverCopies(journal, ids: ids) else {
            Issue.record("REAL the server feed cannot be read")
            return
        }
        var atRevision2 = 0
        var asPlanned = 0
        for original in entries {
            guard let copy = copies[original.id], case .entry(let stored)? = copy.payload else { continue }
            if copy.revision == 2 { atRevision2 += 1 }
            var expected = original
            expected.places = stored.places
            expected.updatedAt = stored.updatedAt
            if (1...PlacePlanner.maxPlaces).contains(stored.places.count),
                stored.places.allSatisfy({ $0.source == .migration }), stored == expected
            {
                asPlanned += 1
            }
        }
        #expect(atRevision2 == entryCount)
        #expect(asPlanned == entryCount)

        // Run 2: the token from the Keychain; nothing to change, no revision moves.
        guard let second = await run([]) else { return }
        for line in PlacesE2E.countLines(second) { print("REAL places run 2: " + line) }
        let noEdits = second.edits == nil
        #expect(noEdits)
        let stillAtRevision2 =
            (try? await PlacesE2E.serverCopies(journal, ids: ids))?.values.filter { $0.revision == 2 }.count ?? -1
        #expect(stillAtRevision2 == entryCount)
        let otherServers = log.otherServers
        let prompts = log.prompts.count
        let pairs = log.pairs
        let puts = log.puts
        #expect(otherServers == 0)
        #expect(prompts == 2)
        #expect(pairs == 1)
        #expect(puts == entryCount)
    }
}

/// The gates and the day rule that keep the places E2E tests (and the real Timeline) right.
@Suite struct PlacesE2EAddressTests {
    @Test func onlyLoopbackHTTPIsAccepted() {
        for text in ["http://127.0.0.1:52011", "http://localhost:8080", "http://[::1]:9000", "HTTP://LOCALHOST:1"] {
            #expect(PlacesE2E.loopbackURL(text) != nil, "\(text)")
        }
        for text in [
            nil, "", "https://127.0.0.1:52011", "http://192.0.2.10:8080", "http://127.0.0.1.example.com",
            "http://user:pass@127.0.0.1:1", "127.0.0.1:52011",
        ] {
            #expect(PlacesE2E.loopbackURL(text) == nil, "\(text ?? "nil")")
        }
    }

    /// The day whose 05:00 window holds the middle, also on the day Brazil's daylight saving time
    /// started in 2018 (4 November, 00:00 → 01:00), where "middle − 5 h" gives the day before.
    @Test func journalDayIsTheDayWindowOfTheMiddle() {
        func day(_ start: String, minutes: Int) -> String? {
            PlacesE2E.journalDay(of: visit(start, minutes: minutes, at: GeoPosition(latitude: -23.55, longitude: -46.63)))
        }
        #expect(day("2026-03-03T10:00:00-03:00", minutes: 60) == "2026-03-03")
        #expect(day("2026-03-03T04:30:00-03:00", minutes: 60) == "2026-03-03")  // middle 05:00
        #expect(day("2026-03-03T04:00:00-03:00", minutes: 60) == "2026-03-02")  // middle 04:30
        #expect(day("2026-03-02T23:00:00-03:00", minutes: 240) == "2026-03-02")  // middle 01:00 on 3 March
        #expect(day("2018-11-04T05:00:00-02:00", minutes: 60) == "2018-11-04")  // middle 05:30, after the change
        #expect(day("2018-11-04T04:00:00-02:00", minutes: 60) == "2018-11-03")  // middle 04:30
    }
}
