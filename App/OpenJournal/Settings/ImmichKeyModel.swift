import Foundation
import Observation
import OpenJournalCore

/// Settings › Change Immich key: checks a new key with Immich the way setup does (Immich 3 or 4, then an asset search
/// with the key), stores it in the Keychain only when it works, then calls `onSaved` (the app makes its media layer
/// again).
///
/// The check only reads from Immich. The key goes to the Keychain only: never to UserDefaults, a log or a message.
@MainActor @Observable
final class ImmichKeyModel {
    /// Why the last "Check and save" stored nothing; nil after a good one.
    private(set) var errorMessage: String?
    private(set) var isWorking = false

    @ObservationIgnored private let immichURL: URL
    @ObservationIgnored private let selector: EndpointSelector?
    @ObservationIgnored private let vault: KeyVault
    @ObservationIgnored private let makeImmich: @Sendable (URL, String) -> ImmichProbe
    @ObservationIgnored private let onSaved: @MainActor () -> Void

    /// `immichURL` is Immich's away address; `selector` (the app's, when it has one) picks the home address too.
    init(
        immichURL: URL, selector: EndpointSelector?, vault: KeyVault,
        makeImmich: @escaping @Sendable (URL, String) -> ImmichProbe, onSaved: @escaping @MainActor () -> Void
    ) {
        self.immichURL = immichURL
        self.selector = selector
        self.vault = vault
        self.makeImmich = makeImmich
        self.onSaved = onSaved
    }

    /// Checks `apiKey` (spaces and line breaks around it dropped) and stores it when Immich takes it. True when stored.
    /// An empty key, or a call while a check runs, does nothing.
    func save(apiKey: String) async -> Bool {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !isWorking else { return false }
        isWorking = true
        defer { isWorking = false }
        errorMessage = nil
        let makeImmich = makeImmich
        let selector = selector ?? EndpointSelector(away: immichURL, home: nil, probe: { _ in false })
        let immich: FailoverEndpoint<any ImmichProbe> = FailoverEndpoint(selector: selector) { makeImmich($0, key) }
        if let problem = await SetupFlow.immichKeyProblem(immich) {
            errorMessage = problem
            return false
        }
        do {
            try vault.store(key, for: .immichAPIKey)
        } catch {
            errorMessage = SetupFlow.vaultMessage
            return false
        }
        onSaved()
        return true
    }
}
