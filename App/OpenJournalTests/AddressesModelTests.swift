import Foundation
import Testing
import OpenJournalCore
@testable import OpenJournal

@MainActor
struct AddressesModelTests {
    /// What the fakes answer, and the addresses they were asked about.
    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var _proven = true
        private var _immichAnswers = true
        private var _asked: [URL] = []
        var proven: Bool {
            get { lock.withLock { _proven } }
            set { lock.withLock { _proven = newValue } }
        }
        var immichAnswers: Bool {
            get { lock.withLock { _immichAnswers } }
            set { lock.withLock { _immichAnswers = newValue } }
        }
        var asked: [URL] { lock.withLock { _asked } }
        func ask(_ url: URL) { lock.withLock { _asked.append(url) } }
    }

    private struct Rig {
        let model: AddressesModel
        let config: AppConfig
        let server: EndpointSelector
        let immich: EndpointSelector
        let answers: Answers
        let suite: String
        func cleanUp() { UserDefaults().removePersistentDomain(forName: suite) }
    }

    private let serverAway = URL(string: "https://journal.example.com")!
    private let immichAway = URL(string: "https://photos.example.com")!

    @MainActor private final class Counter { var value = 0 }

    private func make(
        serverHome: URL? = nil, immichHome: URL? = nil, serverAwayCheck: (@Sendable (URL) async -> Bool)? = nil,
        onSaved: @escaping @MainActor () -> Void = {}
    ) -> Rig {
        let suite = "AddressesModelTests-\(UUID().uuidString)"
        var config = AppConfig(defaults: UserDefaults(suiteName: suite)!)
        config.serverURL = serverAway
        config.immichURL = immichAway
        config.serverHomeURL = serverHome
        config.immichHomeURL = immichHome
        let answers = Answers()
        let endpoints = EndpointFactory(
            makeServerProof: { _, _ in { answers.ask($0); return answers.proven } },
            immichPing: { answers.ask($0); return answers.immichAnswers })
        let server = endpoints.serverSelector(
            away: serverAway, home: serverHome, deviceId: "0123456789abcdef0123456789abcdef", token: "t")
        let immich = endpoints.immichSelector(away: immichAway, home: immichHome, server: server)
        let checks = AddressesModel.Checks(
            serverAway: serverAwayCheck ?? { answers.ask($0); return true },
            serverHome: { answers.ask($0); return answers.proven },
            immich: { answers.ask($0); return answers.immichAnswers })
        let model = AddressesModel(config: config, server: server, immich: immich, checks: checks, onSaved: onSaved)
        return Rig(model: model, config: config, server: server, immich: immich, answers: answers, suite: suite)
    }

    @Test func showsStoredAddresses() {
        let rig = make(serverHome: URL(string: "http://journal.local:8097")!)
        defer { rig.cleanUp() }
        #expect(rig.model.serverAway == serverAway)
        #expect(rig.model.immichAway == immichAway)
        #expect(rig.model.serverHome == "http://journal.local:8097")
        #expect(rig.model.immichHome == "")
        #expect(AddressesModel.cleartextNote == "At home, the token and the Immich key travel unencrypted on your Wi-Fi.")
    }

    @Test func refusesAddressesOffTheLocalNetwork() async {
        let rig = make()
        defer { rig.cleanUp() }
        rig.model.serverHome = "http://journal.example.com:8097"
        rig.model.immichHome = "not an address"
        #expect(await rig.model.save() == .invalid)
        #expect(rig.model.errors[.serverHome] == "Use a home address on your local network (for example a .local name).")
        #expect(rig.model.errors[.immichHome] == "Start the address with http://")
        #expect(rig.config.serverHomeURL == nil)
        #expect(rig.config.immichHomeURL == nil)
        #expect(await rig.server.home == nil)
        // Editing a field clears its error.
        rig.model.serverHome = "http://journal.local:8097"
        #expect(rig.model.errors[.serverHome] == nil)
        #expect(rig.model.errors[.immichHome] != nil)
    }

    @Test func savesReachableHomeAddresses() async {
        let rig = make()
        defer { rig.cleanUp() }
        rig.model.serverHome = " http://journal.local:8097 "
        rig.model.immichHome = "http://journal.local:2283"
        #expect(rig.model.immichHostNote == nil)
        #expect(await rig.model.save() == .saved)
        #expect(rig.model.note == nil)
        #expect(rig.config.serverHomeURL == URL(string: "http://journal.local:8097"))
        #expect(rig.config.immichHomeURL == URL(string: "http://journal.local:2283"))
        // The app uses them at once.
        #expect(await rig.server.home == URL(string: "http://journal.local:8097"))
        #expect(await rig.immich.home == URL(string: "http://journal.local:2283"))
        #expect(rig.model.serverUsing == .home)
        #expect(rig.model.immichUsing == .home)
        #expect(rig.model.serverUsing?.text == "Using home address")
    }

    @Test func unreachableHomeIsSavedWithANote() async {
        let rig = make()
        defer { rig.cleanUp() }
        rig.answers.proven = false
        rig.answers.immichAnswers = false
        rig.model.serverHome = "http://journal.local:8097"
        rig.model.immichHome = "http://journal.local:2283"
        #expect(await rig.model.save() == .savedWithNote)
        #expect(
            rig.model.note
                == "Saved. Not reachable now: the server's home address and Immich's home address. The app uses the away addresses until they answer."
        )
        #expect(rig.config.serverHomeURL == URL(string: "http://journal.local:8097"))
        #expect(rig.config.immichHomeURL == URL(string: "http://journal.local:2283"))
        #expect(rig.model.serverUsing == .away)
        #expect(rig.model.serverUsing?.text == "Using away address")
        #expect(rig.model.immichUsing == .away)

        rig.answers.immichAnswers = true
        rig.model.immichHome = ""
        #expect(await rig.model.save() == .savedWithNote)
        #expect(
            rig.model.note
                == "Saved. Not reachable now: the server's home address. The app uses the away addresses until they answer.")
    }

    @Test func emptyFieldRemovesTheHomeAddress() async {
        let rig = make(serverHome: URL(string: "http://journal.local:8097")!, immichHome: URL(string: "http://journal.local:2283")!)
        defer { rig.cleanUp() }
        rig.model.serverHome = ""
        rig.model.immichHome = "  "
        #expect(await rig.model.save() == .saved)
        #expect(rig.config.serverHomeURL == nil)
        #expect(rig.config.immichHomeURL == nil)
        #expect(await rig.server.home == nil)
        #expect(await rig.immich.home == nil)
        #expect(rig.model.serverUsing == .away)
    }

    @Test func immichOnAnotherHostIsExplained() {
        let rig = make()
        defer { rig.cleanUp() }
        rig.model.serverHome = "http://journal.local:8097"
        rig.model.immichHome = "http://photos.local:2283"
        #expect(rig.model.immichHostNote == "Immich's home address is used only on your proven OpenJournal server's host.")
        rig.model.serverHome = ""
        #expect(rig.model.immichHostNote != nil)
        rig.model.immichHome = ""
        #expect(rig.model.immichHostNote == nil)
        rig.model.serverHome = "http://JOURNAL.local:8097"
        rig.model.immichHome = "http://journal.local:2283"
        #expect(rig.model.immichHostNote == nil)
    }

    @Test func everySaveAsksForASync() async {
        let saves = Counter()
        let rig = make(onSaved: { saves.value += 1 })
        defer { rig.cleanUp() }
        rig.model.serverHome = "http://journal.example.com"
        #expect(await rig.model.save() == .invalid)
        #expect(saves.value == 0)
        rig.model.serverHome = "http://journal.local:8097"
        #expect(await rig.model.save() == .saved)
        #expect(saves.value == 1)
        rig.answers.proven = false
        #expect(await rig.model.save() == .savedWithNote)
        #expect(saves.value == 2)
    }

    @Test func homeAddressInput() {
        #expect(HomeAddressInput("  ") == .empty)
        #expect(HomeAddressInput("homeserver.local:8097") == .invalid(.needsScheme))
        #expect(HomeAddressError.needsScheme.message == "Start the address with http://")
        #expect(HomeAddressInput("ftp://journal.local").validated == .failure(.needsScheme))
        #expect(HomeAddressInput("http://journal.example.com").validated == .failure(.notLocal))
        #expect(HomeAddressError.notLocal.message == HomeAddress.refusedMessage)
        #expect(
            HomeAddressInput(" HTTP://HomeServer.LOCAL.:8097 ").validated
                == .success(URL(string: "http://homeserver.local:8097")))
    }

    @Test func savesHomeAddressesLowercase() async {
        let rig = make()
        defer { rig.cleanUp() }
        rig.model.serverHome = "homeserver.local:8097"
        #expect(await rig.model.save() == .invalid)
        #expect(rig.model.errors[.serverHome] == "Start the address with http://")
        rig.model.serverHome = "http://Journal.LOCAL:8097"
        #expect(await rig.model.save() == .saved)
        #expect(rig.config.serverHomeURL == URL(string: "http://journal.local:8097"))
        #expect(await rig.server.home == URL(string: "http://journal.local:8097"))
    }

    /// Tests answer out of order: a slow, older test never shows its result over a newer one.
    @Test func olderTestResultNeverWins() async throws {
        let held = HeldChecks(answers: [true, false])
        let rig = make(serverAwayCheck: { _ in await held.check() })
        defer { rig.cleanUp() }
        let model = rig.model
        let first = Task { await model.test(.serverAway) }
        try await held.waitForCalls(1)
        let second = Task { await model.test(.serverAway) }
        try await held.waitForCalls(2)
        await held.release(0)
        await first.value
        #expect(model.checks[.serverAway] == .testing)
        await held.release(1)
        await second.value
        #expect(model.checks[.serverAway] == .unreachable)
    }

    @Test func testButtons() async {
        let rig = make()
        defer { rig.cleanUp() }
        await rig.model.test(.serverAway)
        #expect(rig.model.checks[.serverAway] == .connected)
        #expect(rig.model.checks[.serverAway]?.text == "Connected")
        #expect(rig.answers.asked.last == serverAway)

        rig.model.serverHome = "http://journal.local:8097"
        rig.answers.proven = false
        await rig.model.test(.serverHome)
        #expect(rig.model.checks[.serverHome] == .unreachable)
        #expect(rig.model.checks[.serverHome]?.text == "Not reachable now")
        #expect(rig.answers.asked.last == URL(string: "http://journal.local:8097"))
        // A new value drops the old result.
        rig.model.serverHome = "http://journal.local:8098"
        #expect(rig.model.checks[.serverHome] == nil)

        // A field that breaks the rule is not tested.
        let asked = rig.answers.asked.count
        rig.model.immichHome = "http://photos.example.com"
        await rig.model.test(.immichHome)
        #expect(rig.model.checks[.immichHome] == nil)
        #expect(rig.model.errors[.immichHome] == HomeAddress.refusedMessage)
        #expect(rig.answers.asked.count == asked)

        await rig.model.test(.immichAway)
        #expect(rig.model.checks[.immichAway] == .connected)
        #expect(rig.answers.asked.last == immichAway)
    }
}

/// Checks that wait until the test releases them, each with its own answer.
private actor HeldChecks {
    private let answers: [Bool]
    private var waiting: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var calls = 0

    init(answers: [Bool]) { self.answers = answers }

    func check() async -> Bool {
        let index = calls
        calls += 1
        return await withCheckedContinuation { waiting[index] = $0 }
    }

    func release(_ index: Int) {
        waiting.removeValue(forKey: index)?.resume(returning: answers[index])
    }

    /// `calls` counts a check once its continuation is stored (both happen in one actor turn).
    func waitForCalls(_ count: Int) async throws {
        for _ in 0..<1000 where calls < count { try await Task.sleep(for: .milliseconds(2)) }
    }
}
