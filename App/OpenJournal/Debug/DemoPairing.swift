#if DEBUG
import Foundation
import OpenJournalCore

/// Pair again in the `-uitest-memory` app (fake data, for UI tests and screenshots). With "-uitest-unpaired", the
/// server refuses the first token (401): the timeline says "Not paired", and Pair again with any code gives a new
/// token that the server takes.
enum DemoPairing {
    static let firstToken = "uitest-device-token"

    /// The journal server for a token it no longer knows.
    struct RefusingAPI: JournalAPI {
        func allChanges(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
            -> (changes: [Change], cursor: Int64, feedId: String)
        {
            throw OpenJournalAPIError.unauthorized
        }
        func changePages(since: Int64, beforeNextPage: @Sendable () async throws -> Void) async throws
            -> (pages: [ChangesPage], feedId: String)
        {
            throw OpenJournalAPIError.unauthorized
        }
        func putEntry(id: UUID, revision: UInt64, blob: Data) async throws -> PutResult {
            throw OpenJournalAPIError.unauthorized
        }
    }

    /// Pairs with any invite code; the keyring calls go to `keyrings`.
    struct Server: SetupServer {
        let keyrings: any KeyringServer

        func pair(code: String, deviceName: String) async throws -> PairResult {
            try JSONDecoder().decode(
                PairResult.self, from: Data(#"{"deviceId":"uitest-device-2","token":"uitest-device-token-2"}"#.utf8))
        }
        func keyring() async throws -> Keyring? { try await keyrings.keyring() }
        func createKeyring(_ keyring: Keyring) async throws { try await keyrings.createKeyring(keyring) }
    }
}
#endif
