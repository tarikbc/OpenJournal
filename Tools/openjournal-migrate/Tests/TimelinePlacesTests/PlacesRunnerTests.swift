import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore
import Synchronization
import Testing

@testable import TimelinePlaces

private let serverURL = "https://journal.test"
private let deviceService = "OpenJournal places device"
private let invite = FakePlacesServer.inviteCode
private let deviceId = "0123456789abcdef0123456789abcdef"

/// Where the café visit is (São Paulo); Apple names it "Café Girassol".
private let cafe = GeoPosition(latitude: -23.5617, longitude: -46.6917)
/// The journal's own place "Padaria Real", about 500 m from the café.
private let padaria = GeoPosition(latitude: -23.5650, longitude: -46.6950)
/// A visit 20 m from the padaria: it takes the journal's name.
private let padariaVisit = GeoPosition(latitude: -23.56482, longitude: -46.6950)
/// Far from both (about 3 km).
private let park = GeoPosition(latitude: -23.5870, longitude: -46.6580)

/// One iPhone visit segment in São Paulo time.
private func segment(
    _ start: String, minutes: Int, at position: GeoPosition, placeID: String = "ChIJ-cafe-girassol",
    probability: Double = 0.9
) -> String {
    let begin = date(start)
    let formatter = ISO8601DateFormatter()
    formatter.timeZone = TimeZone(identifier: "America/Sao_Paulo")
    formatter.formatOptions = [.withInternetDateTime]
    let end = formatter.string(from: begin.addingTimeInterval(TimeInterval(minutes * 60)))
    return """
        {"startTime":"\(start)","endTime":"\(end)","visit":{"hierarchyLevel":"0","probability":"\(probability)",
        "topCandidate":{"placeID":"\(placeID)","placeLocation":"geo:\(position.latitude),\(position.longitude)",
        "probability":"0.9","semanticType":"UNKNOWN"}}}
        """
}

private func timeline(_ segments: String...) -> String { "[" + segments.joined(separator: ",") + "]" }

/// The default Timeline: the café and the padaria on 2 March, the café on 3 March.
private let defaultTimeline = timeline(
    segment("2026-03-02T09:00:00-03:00", minutes: 90, at: cafe),
    segment("2026-03-02T12:00:00-03:00", minutes: 60, at: padariaVisit, placeID: "ChIJ-padaria"),
    segment("2026-03-03T12:00:00-03:00", minutes: 60, at: cafe))

/// Console lines, prompts, scripted answers to the hidden prompt, and connections of the runs.
final class RunLog: Sendable {
    struct NoAnswer: Error {}
    private struct State {
        var answers: [String] = []
        var prompts: [String] = []
        var lines: [String] = []
        var connections: [String] = []
    }
    private let state = Mutex(State())

    var prompts: [String] { state.withLock { $0.prompts } }
    var lines: [String] { state.withLock { $0.lines } }
    /// `server|token` of each `connect` (`nil` for no token).
    var connections: [String] { state.withLock { $0.connections } }

    func setAnswers(_ answers: [String]) { state.withLock { $0.answers = answers } }
    func say(_ line: String) { state.withLock { $0.lines.append(line) } }
    func connected(_ server: URL, _ token: String?) {
        state.withLock { $0.connections.append("\(server.absoluteString)|\(token ?? "nil")") }
    }
    func answer(_ prompt: String) throws -> String {
        try state.withLock {
            $0.prompts.append(prompt)
            guard !$0.answers.isEmpty else { throw NoAnswer() }
            return $0.answers.removeFirst()
        }
    }
}

/// A places run over fakes: the fake server (with a keyring for one recovery key), the Keychain in
/// memory, scripted answers to the hidden prompt, a fake Apple geocoder and clock, a work folder in
/// a temp folder, and Timeline files in another one. The journal has three titled entries.
@MainActor
final class PlacesRig {
    let server: FakePlacesServer
    let secrets = MemorySecretStore()
    let recovery = RecoveryKey.generate()
    let key = JournalKey.generate()
    let clock = FakeClock()
    let geocoder: FakeGeocoder
    /// The Timeline files (only those).
    let files = TempFiles()
    private let workRoot = TempFiles()
    let log = RunLog()
    var timelines: [URL]

    /// No places; the café and the padaria on its day.
    let walk: Entry
    /// Has a place of its own.
    let tea: Entry
    /// No places, no visit on its day.
    let notes: Entry
    var journal: [Entry] { [walk, tea, notes] }

    init(keyring: Bool = true, geocoder: FakeGeocoder? = nil) throws {
        server = FakePlacesServer(keyring: keyring ? try Keyring.wrap(key, with: recovery) : nil)
        self.geocoder =
            geocoder ?? FakeGeocoder(defaultName: PlaceName(name: "Café Girassol", address: "Rua Augusta 100"))
        timelines = [files.write(defaultTimeline)]
        var walk = entry(day: "2026-03-02", body: "Walked by the river with Ana.")
        walk.title = "River walk"
        var tea = entry(
            day: "2026-03-03", places: [
                Place(
                    name: "Padaria Real", address: "Rua Harmonia 12", latitude: padaria.latitude,
                    longitude: padaria.longitude, source: .search)
            ], body: "Tea at home.")
        tea.title = "Quarta"
        var notes = entry(day: "2026-03-05", body: "Quiet day.")
        notes.title = "Notes"
        (self.walk, self.tea, self.notes) = (walk, tea, notes)
    }

    var recoveryText: String { recovery.displayText }
    /// The work folder (`<temp>/openjournal-places` in a real run).
    var work: URL { workRoot.folder.appendingPathComponent("openjournal-places", isDirectory: true) }
    var store: URL { work.appendingPathComponent("store", isDirectory: true) }

    var dependencies: PlacesDependencies {
        let log = log
        let server = server
        return PlacesDependencies(
            secrets: secrets,
            connect: { url, token in
                log.connected(url, token)
                return server
            },
            readSecret: { prompt in try log.answer(prompt) },
            say: { line in log.say(line) },
            geocoder: geocoder, clock: clock.clock, workFolder: work)
    }

    /// The app has pushed each entry once (revision 1), in this order.
    func seed(_ entries: [Entry]? = nil) async throws {
        for entry in entries ?? journal {
            try await server.appStore(.entry(entry), id: entry.id, revision: 1, key: key)
        }
    }

    func runner(_ arguments: [String], answers: [String]) throws -> PlacesRunner {
        log.setAnswers(answers)
        var all = ["places"]
        for url in timelines { all += ["--timeline", url.path] }
        all += ["--server", serverURL] + arguments
        return PlacesRunner(options: try PlacesOptions.parse(all), dependencies: dependencies)
    }

    @discardableResult
    func run(_ arguments: [String], answers: [String]) async throws -> PlacesSummary {
        try await runner(arguments, answers: answers).run()
    }

    /// The server's row for `id`: its revision and entry (nil when it does not open with `key` or
    /// is deleted).
    func serverEntry(_ id: UUID) async -> (revision: UInt64, entry: Entry?)? {
        guard let row = await server.current(id) else { return nil }
        guard case .entry(let entry)? = try? EntryCipher.open(row.blob, id: id, revision: row.revision, key: key)
        else { return (row.revision, nil) }
        return (row.revision, entry)
    }

    var token: String? { try? secrets.read(service: deviceService, account: serverURL) }

    func remove() {
        files.remove()
        workRoot.remove()
    }
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

private func permissions(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
}

private func edits(
    changed: Int = 0, changedDuringRun: Int = 0, conflict: Int = 0, refused: Int = 0, notSent: Int = 0
) -> EditCounts {
    EditCounts(
        changed: changed, changedDuringRun: changedDuringRun, conflict: conflict, refused: refused, notSent: notSent)
}

@Suite @MainActor struct PlacesRunnerTests {
    // MARK: Dry run and commit

    @Test func dryRunPairsUnlocksAndSendsNothing() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        let summary = try await rig.run(["--invite", invite], answers: [rig.recoveryText])

        #expect(await rig.server.pairedNames == ["Mac places"])
        #expect(rig.token == "token-1")
        #expect(rig.log.connections == ["\(serverURL)|nil", "\(serverURL)|token-1"])
        #expect(rig.log.prompts == ["Recovery key: "])
        #expect(await rig.server.putCount == 0)
        #expect(await rig.geocoder.calls.isEmpty)
        #expect(
            summary.plan
                == PlanCounts(
                    entries: 3, unreadable: 0, withPlaces: 1, toChange: 1, noVisits: 1, badDayOrZone: 0, places: 2,
                    journalNames: 1, toName: 1))
        #expect(summary.timeline.kept == 3)
        #expect(summary.naming == nil)
        #expect(summary.edits == nil)
        #expect(
            rig.log.lines
                == [
                    "Paired as the device \"Mac places\" (id \(deviceId)). Revoke it when you are done: openjournal revoke \(deviceId)",
                    summary.timeline.line,
                ] + summary.plan.lines + [
                    "Names: 1 from your journal; 1 need a name from Apple (1 lookups on --commit, at most 1 a second).",
                    PlacesRunner.dryRunDone, PlacesRunner.tokenStays,
                ])
        #expect(
            PlacesRunner.dryRunDone
                == "Dry run: nothing was changed and nothing was sent to Apple. To add the places, run the same command with --commit."
        )
        #expect(
            PlacesRunner.tokenStays
                == "The device token stays in the Keychain (OpenJournal places device) for the commit run. If you do not run it, revoke the device \"Mac places\" on the server (openjournal devices, then openjournal revoke <id>) and delete the device token: security delete-generic-password -s \"OpenJournal places device\""
        )
        for entry in rig.journal {
            #expect(await rig.serverEntry(entry.id)?.revision == 1)
        }
        #expect(!exists(rig.store))
    }

    @Test func commitAddsPlacesAndPrintsCleanUp() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        let summary = try await rig.run(["--commit", "--invite", invite], answers: [rig.recoveryText])

        let stored = try #require(await rig.serverEntry(rig.walk.id))
        #expect(stored.revision == 2)
        var after = try #require(stored.entry)
        #expect(
            after.places == [
                Place(
                    name: "Café Girassol", address: "Rua Augusta 100", latitude: cafe.latitude,
                    longitude: cafe.longitude, source: .migration),
                Place(
                    name: "Padaria Real", address: "Rua Harmonia 12", latitude: padariaVisit.latitude,
                    longitude: padariaVisit.longitude, source: .migration),
            ])
        after.places = []
        after.updatedAt = rig.walk.updatedAt
        #expect(after == rig.walk)
        #expect(await rig.serverEntry(rig.tea.id)?.revision == 1)
        #expect(await rig.serverEntry(rig.notes.id)?.revision == 1)

        #expect(await rig.geocoder.calls == [cafe])
        let naming = try #require(summary.naming)
        let counts = try #require(summary.edits)
        #expect(naming == NamingCounts(journal: 1, apple: 1, homeOrWork: 0, fallback: 0, lookups: 1))
        #expect(counts == edits(changed: 1))
        #expect(rig.log.lines.suffix(3) == [naming.line, counts.line, PlacesRunner.cleanUp])
        #expect(
            PlacesRunner.cleanUp
                == "Check the places in the app. Then revoke the device \"Mac places\" on the server (openjournal devices, then openjournal revoke <id>) and delete the device token: security delete-generic-password -s \"OpenJournal places device\""
        )
        #expect(!rig.log.lines.contains(PlacesRunner.dryRunDone))
        #expect(!rig.log.lines.contains(PlacesRunner.tokenStays))
        #expect(!exists(rig.store))
    }

    // MARK: Pairing and the device token

    @Test func storedTokenIsReused() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        try await rig.run(["--invite", invite], answers: [rig.recoveryText])

        // An invite next to a stored token is not used.
        try await rig.run(["--commit", "--invite", invite], answers: [rig.recoveryText])
        #expect(await rig.server.pairedNames.count == 1)
        #expect(rig.log.connections.last == "\(serverURL)|token-1")
        #expect(rig.log.lines.contains("This Mac is already paired with this server: the invite is not used."))
        #expect(rig.log.lines.last == PlacesRunner.cleanUp)

        // A rerun without an invite skips the entries that have places now.
        let rerun = try await rig.run(["--commit"], answers: [rig.recoveryText])
        #expect(await rig.server.pairedNames.count == 1)
        #expect(rerun.plan.toChange == 0)
        #expect(rerun.plan.withPlaces == 2)
        #expect(rerun.naming == nil)
        #expect(await rig.geocoder.calls.count == 1)
        #expect(await rig.serverEntry(rig.walk.id)?.revision == 2)
        #expect(rig.log.lines.last == PlacesRunner.cleanUp)
    }

    @Test func failedKeychainWriteEndsWithoutTheDeleteCommand() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        rig.secrets.failWrites(with: SecretStoreError.keychain(-25308))

        try await rig.run(["--invite", invite], answers: [rig.recoveryText])
        #expect(rig.log.lines.contains("The device token cannot be kept in the Keychain: a later run needs a new invite."))
        #expect(rig.log.lines.last == PlacesRunner.dryRunDone)

        // No token kept: the commit run pairs again with a new invite.
        try await rig.run(["--commit", "--invite", invite], answers: [rig.recoveryText])
        #expect(await rig.server.pairedNames.count == 2)
        #expect(rig.log.lines.last == PlacesRunner.cleanUpWithoutToken)
        #expect(
            PlacesRunner.cleanUpWithoutToken
                == "Check the places in the app. Then revoke every \"Mac places\" device on the server (openjournal devices, then openjournal revoke <id>)."
        )
        #expect(!rig.log.lines.contains { $0.contains("delete-generic-password") })
        #expect(rig.secrets.count == 0)
    }

    @Test func needsInviteWithoutToken() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        for arguments in [["--commit"], []] {
            await #expect(throws: PlacesRunError.needsInvite) {
                try await rig.run(arguments, answers: [rig.recoveryText])
            }
        }
        #expect(rig.log.connections.isEmpty)
        #expect(await rig.server.pairedNames.isEmpty)
        #expect(await rig.server.pullCount == 0)
        #expect(rig.log.prompts.isEmpty)
        #expect(
            PlacesMessages.message(for: PlacesRunError.needsInvite)
                == ImportMessages.message(ImportRunError.needsInvite))
    }

    @Test func badInviteIsReported() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        for error in [OpenJournalAPIError.invalidInvite, .pairingLocked] {
            await rig.server.setPairError(error)
            await #expect(throws: PlacesRunError.inviteRejected) {
                try await rig.run(["--commit", "--invite", "WRNG-0000"], answers: [rig.recoveryText])
            }
        }
        #expect(await rig.server.pairedNames == ["Mac places", "Mac places"])
        #expect(rig.secrets.count == 0)
        #expect(rig.log.prompts.isEmpty)
        #expect(await rig.server.pullCount == 0)
        #expect(
            PlacesMessages.message(for: PlacesRunError.inviteRejected)
                == ImportMessages.message(ImportRunError.inviteRejected))
    }

    @Test func unauthorizedDeletesToken() async throws {
        // Refused at the keyring, at the first pull, at the pull before the edits, and at the push.
        for point in ["keyring", "first pull", "edit pull", "push"] {
            let rig = try PlacesRig()
            defer { rig.remove() }
            try await rig.seed()
            try rig.secrets.write("old-token", service: deviceService, account: serverURL)
            let server = rig.server
            switch point {
            case "keyring":
                await server.setUnauthorized(true)
            case "first pull", "edit pull":
                let number = point == "first pull" ? 1 : 2
                await server.setPageHook { pull, _ in
                    if pull == number { await server.setUnauthorized(true) }
                }
            default:
                await server.failPutsAfter(0, with: OpenJournalAPIError.unauthorized)
            }
            let runner = try rig.runner(["--commit"], answers: [rig.recoveryText])
            await #expect(throws: PlacesRunError.deviceRevoked, "\(point)") { try await runner.run() }
            #expect(rig.token == nil, "\(point)")
            #expect(rig.secrets.deleted == ["\(deviceService)|\(serverURL)"], "\(point)")
            #expect(rig.log.connections == ["\(serverURL)|old-token"])
            for entry in rig.journal {
                #expect(await rig.serverEntry(entry.id)?.revision == 1, "\(point)")
            }
            #expect(runner.closingLine(after: PlacesRunError.deviceRevoked) == nil)
            #expect(!exists(rig.store))
        }
        #expect(
            PlacesMessages.message(for: PlacesRunError.deviceRevoked)
                == ImportMessages.message(ImportRunError.deviceRevoked))
    }

    // MARK: Unlocking

    @Test func noKeyringRefused() async throws {
        let rig = try PlacesRig(keyring: false)
        defer { rig.remove() }
        try await rig.seed()
        let runner = try rig.runner(["--invite", invite], answers: [rig.recoveryText])
        await #expect(throws: PlacesRunError.noKeyring) { try await runner.run() }
        #expect(rig.log.prompts.isEmpty)
        #expect(await rig.server.pullCount == 0)
        // The rerun after the journal is set up needs no new invite: the last line keeps the device.
        #expect(rig.token == "token-1")
        #expect(runner.closingLine(after: PlacesRunError.noKeyring) == PlacesRunner.rerunOrCleanUp)
        #expect(PlacesMessages.message(for: PlacesRunError.noKeyring) == "Set up the journal in the app first.")
    }

    @Test func wrongRecoveryKeyAsksThreeTimes() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        let others = (0..<4).map { _ in RecoveryKey.generate().displayText }
        let runner = try rig.runner(["--commit", "--invite", invite], answers: others)
        await #expect(throws: PlacesRunError.recoveryKeyRejected) { try await runner.run() }
        #expect(rig.token == "token-1")
        #expect(runner.closingLine(after: PlacesRunError.recoveryKeyRejected) == PlacesRunner.rerunOrCleanUp)
        #expect(rig.log.prompts == Array(repeating: "Recovery key: ", count: 3))
        #expect(
            rig.log.lines.filter { $0 == "This recovery key does not open the journal on this server." }.count == 3)
        #expect(await rig.server.pullCount == 0)
        #expect(await rig.server.putCount == 0)
        #expect(
            PlacesMessages.message(for: PlacesRunError.recoveryKeyRejected)
                == ImportMessages.message(ImportRunError.recoveryKeyRejected))
    }

    @Test func typoIsReportedAsTypo() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        // A typo, then the key in lower case with spaces (the parser ignores both).
        let spaced = rig.recoveryText.lowercased().replacingOccurrences(of: "-", with: " ")
        try await rig.run(["--commit", "--invite", invite], answers: ["NOT-A-KEY-12345", spaced])
        #expect(rig.log.prompts.count == 2)
        #expect(rig.log.lines.filter { $0 == "That is not a recovery key: check for a typo." }.count == 1)
        #expect(!rig.log.lines.contains { $0.contains("NOT-A-KEY") })
        #expect(rig.log.lines.last == PlacesRunner.cleanUp)
    }

    // MARK: Order and failures

    @Test func timelineProblemsComeBeforePairing() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        let good = rig.timelines[0]

        rig.timelines = [good, rig.files.write("{\"not\": \"a timeline\"}")]
        await #expect(throws: TimelineError.unreadableFile(index: 2)) {
            try await rig.run(["--commit", "--invite", invite], answers: [rig.recoveryText])
        }
        rig.timelines = [rig.files.folder.appendingPathComponent("missing.json"), good]
        await #expect(throws: TimelineError.unreadableFile(index: 1)) {
            try await rig.run(["--invite", invite], answers: [rig.recoveryText])
        }
        // No visit that counts: a 10-minute visit only.
        rig.timelines = [rig.files.write(timeline(segment("2026-03-02T09:00:00-03:00", minutes: 10, at: cafe)))]
        await #expect(throws: TimelineError.noVisits) {
            try await rig.run(["--commit", "--invite", invite], answers: [rig.recoveryText])
        }

        #expect(rig.log.connections.isEmpty)
        #expect(await rig.server.pairedNames.isEmpty)
        #expect(rig.log.prompts.isEmpty)
        #expect(rig.secrets.count == 0)
        #expect(!exists(rig.work))
        #expect(
            PlacesMessages.message(for: TimelineError.unreadableFile(index: 2))
                == "Timeline file 2 cannot be read or is not a Google Maps Timeline export (see README). Nothing was changed."
        )
        #expect(
            PlacesMessages.message(for: TimelineError.noVisits)
                == "The Timeline files hold no visit of 20 minutes or more with probability 0.5 or more. Nothing was changed."
        )
    }

    @Test func geocoderDownSendsNothing() async throws {
        let rig = try PlacesRig(geocoder: FakeGeocoder(failsAll: true))
        defer { rig.remove() }
        try await rig.seed()
        let runner = try rig.runner(["--commit", "--invite", invite], answers: [rig.recoveryText])
        await #expect(throws: NamingError.geocoderUnavailable(lookups: 0)) { try await runner.run() }

        #expect(await rig.server.putCount == 0)
        #expect(await rig.geocoder.calls == Array(repeating: cafe, count: 1 + PlaceNamer.retryWaits.count))
        for entry in rig.journal {
            #expect(await rig.serverEntry(entry.id)?.revision == 1)
        }
        #expect(!rig.log.lines.contains { $0.hasPrefix("Names:") || $0.hasPrefix("Changed:") })
        #expect(!exists(rig.store))
        #expect(rig.token == "token-1")
        #expect(
            runner.closingLine(after: NamingError.geocoderUnavailable(lookups: 0)) == PlacesRunner.rerunOrCleanUp)
        #expect(
            PlacesMessages.message(for: NamingError.geocoderUnavailable(lookups: 7))
                == "Apple reverse geocoding did not answer (7 places looked up). Nothing was sent. Check the network, then run again later."
        )
    }

    @Test func leftoversKeepTheToken() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        // The app pushes an edit of the walk while the command pushes its places.
        let app: Entry = {
            var edited = rig.walk
            edited.body = "Walked by the river with Ana and Bia."
            edited.updatedAt = rig.walk.updatedAt.addingTimeInterval(60)
            return edited
        }()
        let server = rig.server
        let key = rig.key
        await server.setPutHook { id in
            guard id == app.id, await server.current(id)?.revision == 1 else { return }
            try? await server.appStore(.entry(app), id: id, revision: 2, key: key)
        }
        let summary = try await rig.run(["--commit", "--invite", invite], answers: [rig.recoveryText])

        #expect(summary.edits == edits(conflict: 1))
        #expect(rig.log.lines.last == PlacesRunner.leftLine(1))
        #expect(!rig.log.lines.contains(PlacesRunner.cleanUp))
        #expect(rig.token == "token-1")
        #expect(await rig.serverEntry(app.id)?.entry == app)
        #expect(
            PlacesRunner.leftLine(1)
                == "1 entries did not get their places (see the counts above). For a conflict copy, delete in the app the extra copy that has the new places. Then run the same command again. Keep the device and the token for that run."
        )
    }

    @Test func pushStopSaysWhatIsLeft() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        await rig.server.failPutsAfter(0)
        let runner = try rig.runner(["--commit", "--invite", invite], answers: [rig.recoveryText])
        await #expect(throws: PlacesRunError.notAllSent(1)) { try await runner.run() }

        #expect(rig.log.lines.suffix(2) == [edits(notSent: 1).line, PlacesRunner.leftLine(1)])
        #expect(rig.token == "token-1")
        #expect(runner.closingLine(after: PlacesRunError.notAllSent(1)) == nil)
        #expect(await rig.serverEntry(rig.walk.id)?.revision == 1)
        #expect(!exists(rig.store))
        #expect(
            PlacesMessages.message(for: PlacesRunError.notAllSent(3))
                == "The push stopped: 3 entries were not sent. A rerun is safe: run the same command again.")
    }

    @Test func pullStoppedPartWayKeepsTheDevice() async throws {
        for keychainWorks in [true, false] {
            let rig = try PlacesRig()
            defer { rig.remove() }
            try await rig.seed()
            if !keychainWorks { rig.secrets.failWrites(with: SecretStoreError.keychain(-25308)) }
            await rig.server.setPageSize(1)
            await rig.server.setPageHook { pull, page in
                if pull == 1, page == 2 { throw URLError(.networkConnectionLost) }
            }
            let runner = try rig.runner(["--invite", invite], answers: [rig.recoveryText])
            #expect(runner.closingLine(after: URLError(.networkConnectionLost)) == nil)
            await #expect(throws: URLError.self) { try await runner.run() }

            // Thrown before the plan: no counts, nothing named or sent.
            #expect(!rig.log.lines.contains { $0.hasPrefix("Timeline:") || $0.hasPrefix("Journal:") })
            #expect(await rig.geocoder.calls.isEmpty)
            #expect(await rig.server.putCount == 0)
            #expect(!exists(rig.store))
            #expect(
                runner.closingLine(after: URLError(.networkConnectionLost))
                    == (keychainWorks ? PlacesRunner.rerunOrCleanUp : PlacesRunner.rerunOrCleanUpWithoutToken))
        }
        #expect(
            PlacesRunner.rerunOrCleanUp
                == "The device token stays in the Keychain (OpenJournal places device) for a rerun. If you do not run again, revoke the device \"Mac places\" on the server (openjournal devices, then openjournal revoke <id>) and delete the device token: security delete-generic-password -s \"OpenJournal places device\""
        )
        #expect(
            PlacesRunner.rerunOrCleanUpWithoutToken
                == "If you do not run again, revoke every \"Mac places\" device on the server (openjournal devices, then openjournal revoke <id>)."
        )

        // Before pairing there is no device to clean up.
        let rig = try PlacesRig()
        defer { rig.remove() }
        let runner = try rig.runner(["--commit"], answers: [])
        await #expect(throws: PlacesRunError.needsInvite) { try await runner.run() }
        #expect(runner.closingLine(after: PlacesRunError.needsInvite) == nil)
    }

    // MARK: Carried from the editor review

    @Test func newerUnreadableRevisionIsLeftAlone() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        let park4: Entry = {
            var park4 = entry(day: "2026-03-04", body: "Park.")
            park4.title = "Ibirapuera"
            return park4
        }()
        // The park entry first, so the first page holds its readable revision.
        try await rig.seed([park4] + rig.journal)
        rig.timelines = [
            rig.files.write(
                timeline(
                    segment("2026-03-02T09:00:00-03:00", minutes: 90, at: cafe),
                    segment("2026-03-04T09:00:00-03:00", minutes: 90, at: park, placeID: "ChIJ-park")))
        ]
        // Between two pages of the first pull, another device pushes a revision this key cannot open.
        let server = rig.server
        let otherKey = JournalKey.generate()
        var newer = park4
        newer.body = "Park with friends."
        let payload = EntryPayload.entry(newer)
        await server.setPageSize(1)
        await server.setPageHook { pull, page in
            guard pull == 1, page == 2 else { return }
            try await server.appStore(payload, id: park4.id, revision: 2, key: otherKey)
        }
        let summary = try await rig.run(["--commit", "--invite", invite], answers: [rig.recoveryText])

        #expect(summary.plan.entries == 3)
        #expect(summary.plan.unreadable == 1)
        #expect(summary.plan.toChange == 1)
        #expect(summary.edits == edits(changed: 1))
        #expect(await rig.geocoder.calls == [cafe])
        let stored = try #require(await rig.serverEntry(park4.id))
        #expect(stored.revision == 2)
        #expect(stored.entry == nil)
        #expect(await rig.serverEntry(rig.walk.id)?.revision == 2)
        #expect(rig.log.lines.last == PlacesRunner.cleanUp)
    }

    @Test func restoreDuringThePushIsReported() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        // Pulls: 1 the first pull, 2 the pull before the edits, 3 the pull of the push.
        let server = rig.server
        await server.setPageHook { pull, page in
            guard pull == 3, page == 1 else { return }
            await server.restore(toSeq: await server.lastSeq)
        }
        let summary = try await rig.run(["--commit", "--invite", invite], answers: [rig.recoveryText])

        #expect(summary.edits == edits(changed: 1))
        #expect(rig.log.lines.suffix(2) == [PlacesRunner.restoredDuringRun, PlacesRunner.rerunOrCleanUp])
        #expect(!rig.log.lines.contains(PlacesRunner.cleanUp))
        #expect(rig.token == "token-1")
        #expect(
            PlacesRunner.restoredDuringRun
                == "The server was restored from a backup during the run. Check the places in the app, then run the same command again."
        )
        #expect(await rig.serverEntry(rig.walk.id)?.entry?.places.count == 2)
    }

    // MARK: The work folder and the Timeline files

    @Test func workFolderIsLockedAndCleaned() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        // A store left by a killed run.
        try FileManager.default.createDirectory(
            at: rig.store.appendingPathComponent("entries"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: rig.store.appendingPathComponent("state.json"))

        let held = try PlacesWorkFolder(rig.work)
        #expect(!exists(rig.store))
        #expect(held.store == rig.store)
        #expect(permissions(rig.work) == 0o700)
        #expect(permissions(rig.work.appendingPathComponent("places.lock")) == 0o600)

        // Held: another run refuses before pairing.
        await #expect(throws: PlacesRunError.busy) {
            try await rig.run(["--invite", invite], answers: [rig.recoveryText])
        }
        #expect(throws: PlacesRunError.busy) { _ = try PlacesWorkFolder(rig.work) }
        #expect(rig.log.connections.isEmpty)
        #expect(
            PlacesMessages.message(for: PlacesRunError.busy)
                == "Another places run is going on. Nothing was changed. Wait until it ends, then run again.")

        // Released: the store goes with it, and a run goes on.
        try FileManager.default.createDirectory(at: held.store, withIntermediateDirectories: true)
        held.release()
        #expect(!exists(rig.store))
        try await rig.run(["--commit", "--invite", invite], answers: [rig.recoveryText])
        #expect(!exists(rig.store))
        #expect(rig.log.lines.last == PlacesRunner.cleanUp)

        // A file or a link where the folder should be.
        let file = rig.files.write("x")
        #expect(throws: PlacesRunError.workFolder) { _ = try PlacesWorkFolder(file) }
        let link = rig.files.folder.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: rig.work)
        #expect(throws: PlacesRunError.workFolder) { _ = try PlacesWorkFolder(link) }
        #expect(
            PlacesMessages.message(for: PlacesRunError.workFolder)
                == "Cannot use the folder openjournal-places in the temporary folder of this Mac.")

        // A folder that does not exist yet is made with mode 700.
        let fresh = TempFiles()
        defer { fresh.remove() }
        let newFolder = fresh.folder.appendingPathComponent("openjournal-places", isDirectory: true)
        #expect(!exists(newFolder))
        let made = try PlacesWorkFolder(newFolder)
        #expect(permissions(newFolder) == 0o700)
        #expect(permissions(newFolder.appendingPathComponent("places.lock")) == 0o600)
        made.release()
    }

    @Test func runLockReleasedTwiceClosesItsFileOnce() throws {
        let files = TempFiles()
        defer { files.remove() }
        let lockFile = files.folder.appendingPathComponent("test.lock")
        let lock = try RunLock(file: lockFile)
        #expect(throws: RunLockError.busy) { _ = try RunLock(file: lockFile) }
        lock.release()
        // A file opened now can get the lock's old file number: a second release must not close it.
        let other = open(files.write("x").path, O_RDONLY | O_CLOEXEC)
        try #require(other >= 0)
        defer { close(other) }
        lock.release()
        #expect(fcntl(other, F_GETFD) != -1)
        // The lock can be taken again.
        let again = try RunLock(file: lockFile)
        #expect(throws: RunLockError.busy) { _ = try RunLock(file: lockFile) }
        again.release()
        try RunLock(file: lockFile).release()
    }

    @Test func timelineFilesAreOnlyRead() async throws {
        struct FileState: Equatable {
            var bytes: Data
            var modified: Date?
            var permissions: Int?
        }
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        rig.timelines.append(rig.files.write(defaultTimeline))
        let past = Date(timeIntervalSince1970: 1_700_000_000)
        for url in rig.timelines {
            try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: url.path)
        }
        func state() throws -> [FileState] {
            try rig.timelines.map { url in
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                return FileState(
                    bytes: try Data(contentsOf: url), modified: attributes[.modificationDate] as? Date,
                    permissions: (attributes[.posixPermissions] as? NSNumber)?.intValue)
            }
        }
        func names() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: rig.files.folder.path).sorted()
        }
        let before = try state()
        let namesBefore = try names()

        try await rig.run(["--invite", invite], answers: [rig.recoveryText])
        try await rig.run(["--commit"], answers: [rig.recoveryText])
        #expect(await rig.serverEntry(rig.walk.id)?.entry?.places.count == 2)

        #expect(try state() == before)
        #expect(before.allSatisfy { $0.modified == past })
        #expect(try names() == namesBefore)
    }

    // MARK: The console

    @Test func consoleHasNoPrivateText() async throws {
        let rig = try PlacesRig()
        defer { rig.remove() }
        try await rig.seed()
        #expect(rig.journal.allSatisfy { $0.title?.isEmpty == false })
        var messages: [String] = []
        let good = rig.timelines

        rig.timelines = good + [rig.files.write("{\"location\": \"geo:-23.5617,-46.6917\"}")]
        do {
            try await rig.run(["--invite", invite], answers: [])
        } catch {
            messages.append(PlacesMessages.message(for: error))
        }
        rig.timelines = good
        try await rig.run(["--invite", invite], answers: ["TYPO-KEY", rig.recoveryText])
        try await rig.run(["--commit", "--invite", invite], answers: [rig.recoveryText])

        // The names reached the journal, so the checks below look for text that exists.
        #expect(await rig.serverEntry(rig.walk.id)?.entry?.places.map(\.name) == ["Café Girassol", "Padaria Real"])
        let forbidden =
            [
                "River walk", "Quarta", "Notes", "river", "Ana", "Tea", "Walked", "Quiet", "Café", "Girassol",
                "Rua Augusta", "Padaria", "Harmonia", "ChIJ", "23.56", "46.69", "2026-03-0", "journal.test",
                rig.files.folder.path, "file-1", "token-1", "TYPO-KEY", invite, rig.recoveryText,
            ] + rig.timelines.map(\.path)
        #expect(rig.log.lines.count > 10)
        #expect(messages.count == 1)
        for line in rig.log.lines + rig.log.prompts + messages {
            for word in forbidden {
                #expect(!line.contains(word), "a console line holds private text")
            }
        }
    }

    @Test func errorMessagesAreFixed() {
        let failing = URL(string: "https://secret-host.example/v1/entries/6a1f9b2c")!
        let urlError = URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: failing])
        let errors: [any Error] = [
            urlError, OpenJournalAPIError.http(502), OpenJournalAPIError.feedChanged, OpenJournalAPIError.unauthorized,
            OpenJournalAPIError.invalidInvite, OpenJournalAPIError.conflict(currentRevision: 3),
            PlacesWriteError.serverRestored, PlacesWriteError.writeInDryRun, LocalStoreError.unsupportedSchema(9),
            SecretStoreError.keychain(-128), HiddenPromptError.noTerminal, CancellationError(),
            CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: "/x/location-history.json"]),
            NamingError.geocoderUnavailable(lookups: 2), TimelineError.noVisits, TimelineError.unreadableFile(index: 1),
            PlacesRunError.needsInvite, PlacesRunError.inviteRejected, PlacesRunError.deviceRevoked,
            PlacesRunError.noKeyring, PlacesRunError.recoveryKeyRejected, PlacesRunError.busy,
            PlacesRunError.workFolder, PlacesRunError.notAllSent(2),
        ]
        for error in errors {
            let message = PlacesMessages.message(for: error)
            #expect(!message.isEmpty)
            #expect(!message.contains("secret-host"))
            #expect(!message.contains("6a1f9b2c"))
            #expect(!message.contains("location-history"))
        }
        #expect(PlacesMessages.message(for: urlError).contains("URLError -1001"))
        #expect(PlacesMessages.message(for: SecretStoreError.keychain(-128)).contains("-128"))
        #expect(
            PlacesMessages.message(for: HiddenPromptError.noTerminal)
                == "Run the command in Terminal: the recovery key is typed at a hidden prompt.")
        #expect(PlacesMessages.message(for: UsageError("Use it so.")) == "Use it so.")
        // Core's pull that found the restore may have pushed back entries: only the places were not added.
        #expect(
            PlacesMessages.message(for: PlacesWriteError.serverRestored)
                == "The OpenJournal server was restored from a backup during the run. No places were added. Open the app and let it sync, then run the same command again."
        )
    }
}
