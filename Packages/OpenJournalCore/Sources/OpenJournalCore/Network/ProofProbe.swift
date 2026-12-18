import CryptoKit
import Foundation

/// Checks that a home address is this device's own OpenJournal server before the app sends its token there.
///
/// A home address may be plain HTTP on the local network, where any host can answer to a `.local` name. The device
/// sends a fresh random nonce and its device id, never the token, to `POST /v1/proof`. Only its own server can answer
/// with `HMAC-SHA256(SHA-256(token), "openjournal-proof-v1|" + host + "|" + nonce + "|" + deviceId)` (spec/FORMAT.md
/// section 3), because only that server stored the token hash at pairing. `host` is the address the device asked
/// (`origin(of:)`), so a proof the real server made under another name (for example through its away address) never
/// verifies, and the request follows no redirect. Anything else counts as "not my server".
public enum ProofProbe {
    static let context = "openjournal-proof-v1"

    /// The proof the device's own server gives for `nonce`. The key is the SHA-256 of the token's UTF-8 bytes, the
    /// hash the server stored at pairing.
    public static func proof(token: String, host: String, nonce: String, deviceId: String) -> Data {
        Data(
            HMAC<SHA256>.authenticationCode(
                for: message(host: host, nonce: nonce, deviceId: deviceId), using: key(token: token)))
    }

    /// The host of `url` as a server sees it in the Host header: lowercase, IPv6 in brackets, and the port unless it
    /// is the scheme's default.
    public static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), var host = url.host(percentEncoded: true)?.lowercased(),
            !host.isEmpty
        else { return nil }
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        guard let port = url.port else { return host }
        let isDefault = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
        return isDefault ? host : "\(host):\(port)"
    }

    /// 16 random bytes as 32 lowercase hex characters.
    public static func makeNonce() -> String {
        SymmetricKey(size: .bits128).withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// A probe for `EndpointSelector`: true only when the server at the address answers this device's proof within
    /// `timeout`. The token is not kept: only the key derived from it.
    public static func openJournal(
        deviceId: String, token: String, session: URLSession = HealthProbe.makeSession(),
        timeout: Duration = HealthProbe.timeout
    ) -> @Sendable (URL) async -> Bool {
        let key = key(token: token)
        return { url in
            guard let host = origin(of: url) else { return false }
            return await HealthProbe.withTimeout(timeout) {
                let nonce = makeNonce()
                let client = OpenJournalClient(baseURL: url, token: nil, session: session)
                guard let proof = try? await client.proof(deviceId: deviceId, nonce: nonce) else { return false }
                // Constant-time comparison.
                return HMAC<SHA256>.isValidAuthenticationCode(
                    proof, authenticating: message(host: host, nonce: nonce, deviceId: deviceId), using: key)
            }
        }
    }

    private static func key(token: String) -> SymmetricKey {
        SymmetricKey(data: SHA256.hash(data: Data(token.utf8)))
    }

    private static func message(host: String, nonce: String, deviceId: String) -> Data {
        Data("\(context)|\(host)|\(nonce)|\(deviceId)".utf8)
    }
}
