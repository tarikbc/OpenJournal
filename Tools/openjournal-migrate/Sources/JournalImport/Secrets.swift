import Darwin
import Foundation
import Security

/// Where the import keeps and reads secrets: the device token of the OpenJournal server, and an
/// Immich upload key the user stored. `KeychainSecretStore` is the real one; tests use one in
/// memory. Values are never printed or written to a file.
public protocol SecretStore: Sendable {
    /// The value of the item, or nil when there is none. `account == nil` reads the first item of
    /// the service (for an item the user made with `security add-generic-password -s <service>`).
    func read(service: String, account: String?) throws -> String?
    /// Adds the item, or replaces its value.
    func write(_ value: String, service: String, account: String) throws
    /// Removes the item. No item is not an error.
    func delete(service: String, account: String) throws
}

/// A Keychain call that failed. It holds only the `OSStatus`, never a service, an account or a
/// value.
public enum SecretStoreError: Error, Equatable, Sendable {
    case keychain(OSStatus)
}

/// Generic passwords in the login Keychain. On macOS that is a file-based keychain: the
/// accessibility class set here (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`) applies only to
/// the data protection keychain, not to it. An item is not synced to iCloud, is readable while the
/// login keychain is unlocked, and moves with the keychain file (backups, Migration Assistant):
/// delete the device token when the import is done.
public struct KeychainSecretStore: SecretStore {
    public init() {}

    public func read(service: String, account: String?) throws -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
        guard let data = result as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public func write(_ value: String, service: String, account: String) throws {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let data = Data(value.utf8)
        var add = item
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw SecretStoreError.keychain(status) }
    }

    public func delete(service: String, account: String) throws {
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SecretStoreError.keychain(status) }
    }
}

/// Why a hidden prompt gave no text.
public enum HiddenPromptError: Error, Equatable, Sendable {
    /// No terminal to type at (for example a pipe or a script): the import asks for the recovery
    /// key only at a hidden prompt.
    case noTerminal
}

/// A prompt on the terminal (`/dev/tty`) whose typed text does not show on the screen.
public enum HiddenPrompt {
    /// True when this process can open its terminal, so `read` can ask.
    public static var hasTerminal: Bool {
        let fd = open("/dev/tty", O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    /// Asks with `readpassphrase(3)` at the terminal only (`RPP_REQUIRE_TTY`: never from standard
    /// input), and zeroes its buffer after use. Throws `noTerminal` without a terminal.
    public static func read(_ prompt: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: 512)
        defer { _ = memset_s(&buffer, buffer.count, 0, buffer.count) }
        guard readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
            throw HiddenPromptError.noTerminal
        }
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        return buffer.withUnsafeBufferPointer { pointer in
            String(
                decoding: UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(pointer)[0..<length]), as: UTF8.self)
        }
    }
}
