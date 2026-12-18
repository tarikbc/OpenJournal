import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The rule for a home address: the address the app uses on the home network, next to the away address.
///
/// `https` is always fine. Plain `http` is fine only for a host on the local network: a `.local` name, or a private
/// or link-local IP (10/8, 172.16/12, 192.168/16, 169.254/16, fc00::/7, fe80::/10). The system allows plain HTTP to
/// these hosts only (App Transport Security `NSAllowsLocalNetworking`). No user or password in the address.
public enum HomeAddress {
    public static let refusedMessage = "Use a home address on your local network (for example a .local name)."

    public static func isAllowed(_ url: URL) -> Bool {
        guard let host = url.host(percentEncoded: false), !host.isEmpty, url.user() == nil, url.password() == nil
        else { return false }
        switch url.scheme?.lowercased() {
        case "https": return true
        case "http": return isLocalNetworkHost(host)
        default: return false
        }
    }

    /// The address as the network reports it back: lowercase scheme and host, no trailing dot on the host. The path
    /// is kept. Store home addresses this way, so the proof check compares like with like.
    public static func normalized(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.scheme = components.scheme?.lowercased()
        if var host = components.percentEncodedHost?.lowercased() {
            if host.hasSuffix(".") { host.removeLast() }
            components.percentEncodedHost = host
        }
        return components.url ?? url
    }

    /// The two addresses name the same host (case and a trailing dot ignored; scheme and port may differ).
    public static func sameHost(_ a: URL, _ b: URL) -> Bool {
        guard let first = normalizedHost(a), let second = normalizedHost(b) else { return false }
        return first == second
    }

    private static func normalizedHost(_ url: URL) -> String? {
        guard var host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        return host
    }

    /// A `.local` name, or a private or link-local IP address.
    static func isLocalNetworkHost(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        if name.hasSuffix(".local") { return name.count > ".local".count && !name.hasPrefix(".") }
        if let bytes = ipv4Bytes(name) { return isPrivate(ipv4: bytes) }
        // An IPv6 host may carry a zone ("fe80::1%en0"). The zone does not change the range.
        let address = name.split(separator: "%", maxSplits: 1).first.map(String.init) ?? name
        if let bytes = ipv6Bytes(address) { return isPrivate(ipv6: bytes) }
        return false
    }

    private static func isPrivate(ipv4 b: [UInt8]) -> Bool {
        switch (b[0], b[1]) {
        case (10, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        case (169, 254): return true
        default: return false
        }
    }

    private static func isPrivate(ipv6 b: [UInt8]) -> Bool {
        // fc00::/7 (unique local) or fe80::/10 (link-local).
        (b[0] & 0xFE) == 0xFC || (b[0] == 0xFE && (b[1] & 0xC0) == 0x80)
    }

    private static func ipv4Bytes(_ text: String) -> [UInt8]? {
        var address = in_addr()
        guard inet_pton(AF_INET, text, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    private static func ipv6Bytes(_ text: String) -> [UInt8]? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, text, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }
}
