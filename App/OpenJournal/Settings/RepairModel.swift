import Foundation
import Observation
import OpenJournalCore

/// Pair again (the timeline's "Not paired" note, Settings › Sync): a new invite code pairs this iPhone with the server
/// again, on the server's away address (pairing never uses the home address) and with no token.
///
/// Before anything is stored, it reads the server's keyring with the new token: one that differs from this iPhone's
/// copy belongs to another journal, and the pairing stops there (no token stored, no sync). Otherwise `onPaired` takes
/// the new pairing (`AppModel.replacePairing`). The invite code and the token go to no log and no message.
@MainActor @Observable
final class RepairModel: Identifiable {
    enum Outcome: Equatable { case paired, otherJournal }

    static let otherJournalMessage = "This server holds another journal. Your entries stay on this iPhone."

    /// Why the last "Pair" did not pair; nil after a good one.
    private(set) var errorMessage: String?
    private(set) var isWorking = false

    @ObservationIgnored private let serverURL: URL
    @ObservationIgnored private let deviceName: String
    @ObservationIgnored private let cachedKeyring: Keyring?
    @ObservationIgnored private let makeServer: @Sendable (URL, String?) -> any SetupServer
    @ObservationIgnored private let onPaired: @MainActor (PairResult) async -> Void
    /// A pairing whose keyring read failed: the next try reads again with it and does not send the used invite again.
    @ObservationIgnored private var pairing: PairResult?

    /// `serverURL` is the server's away address.
    init(
        serverURL: URL, deviceName: String, cachedKeyring: Keyring?,
        makeServer: @escaping @Sendable (URL, String?) -> any SetupServer,
        onPaired: @escaping @MainActor (PairResult) async -> Void
    ) {
        self.serverURL = serverURL
        self.deviceName = deviceName
        self.cachedKeyring = cachedKeyring
        self.makeServer = makeServer
        self.onPaired = onPaired
    }

    /// Pairs with `inviteCode` (spaces and line breaks around it dropped). Nil when it failed (`errorMessage` says
    /// why), or while a try runs.
    func pair(inviteCode: String) async -> Outcome? {
        guard !isWorking else { return nil }
        isWorking = true
        defer { isWorking = false }
        errorMessage = nil
        let code = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let result: PairResult
            if let pairing {
                result = pairing
            } else {
                result = try await makeServer(serverURL, nil).pair(code: code, deviceName: deviceName)
                pairing = result
            }
            let onServer = try await makeServer(serverURL, result.token).keyring()
            if let onServer, let cachedKeyring, onServer != cachedKeyring {
                pairing = nil
                errorMessage = Self.otherJournalMessage
                return .otherJournal
            }
            pairing = nil
            await onPaired(result)
            return .paired
        } catch {
            errorMessage = SetupFlow.pairingMessage(for: error)
            return nil
        }
    }
}
