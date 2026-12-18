#if DEBUG
import Foundation
import OpenJournalCore

/// The keyring of the `-uitest-memory` journal (fake data, for UI tests and screenshots). By default the server holds
/// the journal key wrapped with `recoveryKey`, and this iPhone has no copy yet (it takes the server's at the first
/// sync).
///
/// - "-uitest-keyring-missing": the server has no keyring, and this iPhone has no copy.
/// - "-uitest-keyring-other": the server holds another journal's keyring; this iPhone's copy is its own.
/// - "-uitest-keyring-offline": the keyring calls fail in transport, and this iPhone has no copy.
struct DemoKeyring {
    /// A made-up recovery key: 32 bytes of 7, "0W3GE-1R70W-3GE1R-70W3G-E1R70-W3GE1-R70W3-GE1R7-0W3GE-1R70W-3ZRW8".
    static let recoveryKey = try! RecoveryKey(rawRepresentation: Data(repeating: 7, count: 32))

    /// The keyring the server holds.
    let onServer: Keyring?
    let isOffline: Bool

    /// Reads the arguments, and stores this iPhone's copy in `config` when they ask for one.
    init(arguments: [String], key: JournalKey, config: inout AppConfig) {
        let own = try? Keyring.wrap(key, with: Self.recoveryKey)
        isOffline = arguments.contains("-uitest-keyring-offline")
        if arguments.contains("-uitest-keyring-missing") || isOffline {
            onServer = nil
        } else if arguments.contains("-uitest-keyring-other") {
            onServer = try? Keyring.wrap(.generate(), with: .generate())
            config.cachedKeyring = own
        } else {
            onServer = own
        }
    }
}

/// A keyring server that cannot be reached.
struct OfflineKeyringServer: KeyringServer {
    func keyring() async throws -> Keyring? { throw URLError(.notConnectedToInternet) }
    func createKeyring(_ keyring: Keyring) async throws { throw URLError(.notConnectedToInternet) }
}
#endif
