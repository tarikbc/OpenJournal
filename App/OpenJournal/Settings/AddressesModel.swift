import Foundation
import Observation
import OpenJournalCore

/// The Addresses sheet: shows both away addresses, edits both home addresses, tests each address, and shows which
/// address the app uses now. Holds no secret: the checks it gets already hold what they need.
@MainActor
@Observable
final class AddressesModel: Identifiable {
    enum Field: Hashable { case serverAway, serverHome, immichAway, immichHome }

    enum Check: Equatable {
        case testing, connected, unreachable

        var text: String {
            switch self {
            case .testing: "Testing…"
            case .connected: "Connected"
            case .unreachable: "Not reachable now"
            }
        }
    }

    enum Using: Equatable {
        case home, away

        var text: String {
            switch self {
            case .home: "Using home address"
            case .away: "Using away address"
            }
        }
    }

    enum SaveOutcome: Equatable {
        /// A home address breaks the rule: nothing was saved.
        case invalid
        case saved
        /// Saved, but a home address does not answer now: `note` says which.
        case savedWithNote
    }

    /// How each address is tested. The server's home address must prove itself, the same check the app uses.
    struct Checks: Sendable {
        var serverAway: @Sendable (URL) async -> Bool
        var serverHome: @Sendable (URL) async -> Bool
        var immich: @Sendable (URL) async -> Bool
    }

    static let cleartextNote = "At home, the token and the Immich key travel unencrypted on your Wi-Fi."
    static let immichHostMessage = "Immich's home address is used only on your proven OpenJournal server's host."

    let serverAway: URL
    let immichAway: URL?
    var serverHome: String { didSet { if serverHome != oldValue { edited(.serverHome) } } }
    var immichHome: String { didSet { if immichHome != oldValue { edited(.immichHome) } } }
    private(set) var checks: [Field: Check] = [:]
    private(set) var errors: [Field: String] = [:]
    private(set) var serverUsing: Using?
    private(set) var immichUsing: Using?
    /// After a save with a home address that does not answer now.
    private(set) var note: String?
    private(set) var isSaving = false

    @ObservationIgnored private var config: AppConfig
    @ObservationIgnored private let server: EndpointSelector
    @ObservationIgnored private let immich: EndpointSelector?
    @ObservationIgnored private let tests: Checks
    @ObservationIgnored private let onSaved: @MainActor () -> Void
    /// The latest test run of each field. A run that is not the latest drops its result.
    @ObservationIgnored private var testRuns: [Field: Int] = [:]

    /// `onSaved` runs after every save that stored the addresses.
    init(
        config: AppConfig, server: EndpointSelector, immich: EndpointSelector?, checks: Checks,
        onSaved: @escaping @MainActor () -> Void = {}
    ) {
        self.config = config
        self.server = server
        self.immich = immich
        self.tests = checks
        self.onSaved = onSaved
        serverAway = server.away
        immichAway = immich?.away
        serverHome = config.serverHomeURL?.absoluteString ?? ""
        immichHome = config.immichHomeURL?.absoluteString ?? ""
    }

    /// Shown when Immich's home address is not on the host of the server's home address: it is never used then.
    var immichHostNote: String? {
        guard let immichURL = HomeAddressInput(immichHome).url else { return nil }
        guard let serverURL = HomeAddressInput(serverHome).url, HomeAddress.sameHost(immichURL, serverURL) else {
            return Self.immichHostMessage
        }
        return nil
    }

    /// Picks the addresses again (this may probe) and shows which ones the app uses.
    func refreshUsing() async {
        serverUsing = await server.current() == server.away ? .away : .home
        if let immich {
            immichUsing = await immich.current() == immich.away ? .away : .home
        }
    }

    func test(_ field: Field) async {
        let url: URL
        switch field {
        case .serverAway: url = serverAway
        case .immichAway:
            guard let immichAway else { return }
            url = immichAway
        case .serverHome, .immichHome:
            guard let home = validatedHome(field), let home else { return }
            url = home
        }
        let run = nextRun(field)
        checks[field] = .testing
        let answered = await check(field, url)
        // A newer test, or an edit of the field, came after this one: its result is out of date.
        guard testRuns[field] == run else { return }
        checks[field] = answered ? .connected : .unreachable
    }

    /// Stores valid home addresses and makes the app use them at once. A home address that does not answer now is
    /// still saved, with a note.
    func save() async -> SaveOutcome {
        guard !isSaving else { return .invalid }
        let serverURL = validatedHome(.serverHome)
        let immichURL = validatedHome(.immichHome)
        guard let serverURL, let immichURL else { return .invalid }
        isSaving = true
        defer { isSaving = false }
        config.serverHomeURL = serverURL
        config.immichHomeURL = immichURL
        await server.setHome(serverURL)
        await immich?.setHome(immichURL)

        var silent: [String] = []
        if let serverURL, !(await tests.serverHome(serverURL)) { silent.append("the server's home address") }
        if let immichURL, !(await tests.immich(immichURL)) { silent.append("Immich's home address") }
        note = silent.isEmpty
            ? nil
            : "Saved. Not reachable now: \(silent.joined(separator: " and ")). "
                + "The app uses the away addresses until they answer."
        await refreshUsing()
        onSaved()
        return note == nil ? .saved : .savedWithNote
    }

    // MARK: Helpers

    /// The home address of `field` (nil for an empty field), or nil with an error shown when it breaks the rule.
    private func validatedHome(_ field: Field) -> URL?? {
        let text = field == .serverHome ? serverHome : immichHome
        switch HomeAddressInput(text).validated {
        case .success(let url):
            errors[field] = nil
            return .some(url)
        case .failure(let error):
            errors[field] = error.message
            return nil
        }
    }

    private func check(_ field: Field, _ url: URL) async -> Bool {
        switch field {
        case .serverAway: await tests.serverAway(url)
        case .serverHome: await tests.serverHome(url)
        case .immichAway, .immichHome: await tests.immich(url)
        }
    }

    private func edited(_ field: Field) {
        _ = nextRun(field)
        errors[field] = nil
        checks[field] = nil
        note = nil
    }

    private func nextRun(_ field: Field) -> Int {
        let run = (testRuns[field] ?? 0) + 1
        testRuns[field] = run
        return run
    }
}
