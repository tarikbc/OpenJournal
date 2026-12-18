import Foundation
import LocalAuthentication
import OpenJournalCore
import Security

enum SecretName: String, Sendable {
    case deviceToken
    case immichAPIKey
}

protocol KeyVault: Sendable {
    func storeJournalKey(_ key: JournalKey) throws
    func journalKey(reason: String) async throws -> JournalKey
    func hasJournalKey() -> Bool
    func store(_ secret: String, for name: SecretName) throws
    /// Nil when no such secret is stored. Throws when the Keychain cannot read it now: before the first unlock after a
    /// restart (`errSecInteractionNotAllowed`, for example in a background launch for the bedtime check) or on another
    /// Keychain failure. A throw never means "not stored".
    func secret(_ name: SecretName) throws -> String?
    func removeAll() throws
}

/// A Keychain failure. It carries only the OSStatus, never a secret value.
enum KeyVaultError: Error, Equatable {
    case keychain(OSStatus)
    /// The journal key is missing, or Face ID changed and the Keychain invalidated it.
    case notFound
    case accessControlFailed(domain: String, code: Int)
    case malformedValue
}

final class KeychainVault: KeyVault {
    static let service = "io.github.openjournal"
    private static let journalKeyAccount = "journal-key"

    init() {}

    // MARK: Journal key

    func storeJournalKey(_ key: JournalKey) throws {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, &error
        ) else {
            let cfError = error?.takeRetainedValue()
            throw KeyVaultError.accessControlFailed(
                domain: cfError.map { CFErrorGetDomain($0) as String } ?? "unknown",
                code: cfError.map { CFErrorGetCode($0) } ?? Int(errSecParam)
            )
        }
        try Self.replace(account: Self.journalKeyAccount, value: Self.encodeJournalKey(key)) { attributes in
            attributes[kSecAttrAccessControl as String] = access
        }
    }

    func journalKey(reason: String) async throws -> JournalKey {
        // SecItemCopyMatching blocks while Face ID shows, so it runs off the main actor.
        try await Task.detached(priority: .userInitiated) {
            let context = LAContext()
            context.localizedReason = reason
            var query = Self.baseQuery(account: Self.journalKeyAccount)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            query[kSecUseAuthenticationContext as String] = context
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { throw KeyVaultError.notFound }
            guard status == errSecSuccess, let data = result as? Data else { throw KeyVaultError.keychain(status) }
            return try Self.decodeJournalKey(data)
        }.value
    }

    func hasJournalKey() -> Bool {
        let context = LAContext()
        context.interactionNotAllowed = true
        var query = Self.baseQuery(account: Self.journalKeyAccount)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationContext as String] = context
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    // MARK: Secrets

    func store(_ secret: String, for name: SecretName) throws {
        try Self.replace(account: name.rawValue, value: Data(secret.utf8)) { attributes in
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
    }

    func secret(_ name: SecretName) throws -> String? {
        var query = Self.baseQuery(account: name.rawValue)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeyVaultError.keychain(status) }
        guard let string = String(data: data, encoding: .utf8) else { throw KeyVaultError.malformedValue }
        return string
    }

    func removeAll() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeyVaultError.keychain(status) }
    }

    // MARK: Encoding

    /// 4-byte big-endian key version, then the 32 key bytes.
    static func encodeJournalKey(_ key: JournalKey) -> Data {
        var data = Data()
        withUnsafeBytes(of: key.keyVersion.bigEndian) { data.append(contentsOf: $0) }
        data.append(key.rawRepresentation)
        return data
    }

    static func decodeJournalKey(_ data: Data) throws -> JournalKey {
        guard data.count == 36 else { throw KeyVaultError.malformedValue }
        let bytes = [UInt8](data)
        let version = bytes[0..<4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        do {
            return try JournalKey(rawRepresentation: Data(bytes[4...]), keyVersion: version)
        } catch {
            throw KeyVaultError.malformedValue
        }
    }

    // MARK: Helpers

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
    }

    /// Delete then add.
    private static func replace(account: String, value: Data, configure: (inout [String: Any]) -> Void) throws {
        let deleteStatus = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
            throw KeyVaultError.keychain(deleteStatus)
        }
        var attributes = baseQuery(account: account)
        attributes[kSecValueData as String] = value
        configure(&attributes)
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeyVaultError.keychain(status) }
    }
}

#if DEBUG
/// In-memory vault for tests and the UI-test mode.
final class MemoryVault: KeyVault, @unchecked Sendable {
    private let lock = NSLock()
    private var key: JournalKey?
    private var secrets: [SecretName: String] = [:]
    private var _failure: Error?
    private var _secretFailure: Error?
    private var _lastReason: String?
    private var holding = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var _readsStarted = 0

    init() {}

    /// When set, `journalKey(reason:)` throws this error (for example `LAError(.userCancel)`).
    var failure: Error? {
        get { lock.withLock { _failure } }
        set { lock.withLock { _failure = newValue } }
    }

    /// When set, `secret(_:)` throws this error, as the Keychain does before the first unlock after a restart
    /// (`KeyVaultError.keychain(errSecInteractionNotAllowed)`).
    var secretFailure: Error? {
        get { lock.withLock { _secretFailure } }
        set { lock.withLock { _secretFailure = newValue } }
    }

    var lastReason: String? { lock.withLock { _lastReason } }

    var readsStarted: Int { lock.withLock { _readsStarted } }

    /// Makes `journalKey(reason:)` suspend until `releaseReads()` runs.
    func holdReads() { lock.withLock { holding = true } }

    func releaseReads() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            holding = false
            defer { waiters = [] }
            return waiters
        }
        pending.forEach { $0.resume() }
    }

    func storeJournalKey(_ key: JournalKey) throws { lock.withLock { self.key = key } }

    func journalKey(reason: String) async throws -> JournalKey {
        lock.withLock { _readsStarted += 1 }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                if holding { waiters.append(continuation); return false }
                return true
            }
            if resumeNow { continuation.resume() }
        }
        return try lock.withLock {
            _lastReason = reason
            if let _failure { throw _failure }
            guard let key else { throw KeyVaultError.notFound }
            return key
        }
    }

    func hasJournalKey() -> Bool { lock.withLock { key != nil } }
    func store(_ secret: String, for name: SecretName) throws { lock.withLock { secrets[name] = secret } }
    func secret(_ name: SecretName) throws -> String? {
        try lock.withLock {
            if let _secretFailure { throw _secretFailure }
            return secrets[name]
        }
    }
    func removeAll() throws { lock.withLock { key = nil; secrets = [:] } }
}
#endif
