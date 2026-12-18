import Foundation
import OpenJournalCore

/// Makes the address selectors for the server and Immich.
///
/// The server's home address is used only after it proves it knows this iPhone's token (`ProofProbe`): a `.local`
/// name can be spoofed on any network, and the home address may be plain HTTP. Immich cannot prove anything, so its
/// home address is used only on the host of the proven server's home address. Away addresses are HTTPS and are used
/// whenever home is not proven.
struct EndpointFactory: Sendable {
    var makeServerProof: @Sendable (_ deviceId: String, _ token: String) -> @Sendable (URL) async -> Bool = {
        ProofProbe.openJournal(deviceId: $0, token: $1)
    }
    var immichPing: @Sendable (URL) async -> Bool = HealthProbe.immich()

    /// Without a device id and token nothing can prove itself, so the home address is never picked. With `network`,
    /// a choice made on one network is never used on the next.
    func serverSelector(
        away: URL, home: URL?, deviceId: String?, token: String?, network: NetworkGeneration? = nil
    ) -> EndpointSelector {
        let home = home.map(HomeAddress.normalized)
        guard let deviceId, !deviceId.isEmpty, let token, !token.isEmpty else {
            return EndpointSelector(away: away, home: home, probe: { _ in false }, network: network)
        }
        return EndpointSelector(away: away, home: home, probe: makeServerProof(deviceId, token), network: network)
    }

    /// Immich's home choice follows the server's network and never outlives the server's proof.
    func immichSelector(away: URL, home: URL?, server: EndpointSelector) -> EndpointSelector {
        EndpointSelector.immich(away: away, home: home.map(HomeAddress.normalized), server: server, ping: immichPing)
    }
}
