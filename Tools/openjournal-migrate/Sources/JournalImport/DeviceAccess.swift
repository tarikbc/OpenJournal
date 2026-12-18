import Darwin
import Foundation
import OpenJournalCore
import Synchronization

// What `import` and `places` share to reach the journal on an OpenJournal server: one run at a time
// (`RunLock`), a device paired once with its token in the Keychain (`DevicePairing`), and the
// journal key from a recovery key typed at a hidden prompt (`RecoveryKeyPrompt`).

/// Why a `RunLock` cannot be taken.
public enum RunLockError: Error, Equatable, Sendable {
    /// Another run holds the lock.
    case busy
    /// The lock file cannot be opened (or locked for another reason).
    case cannotOpen
}

/// The lock of one run: `flock` on a file (created with mode 600, never through a link) for the
/// length of a run. `release()` drops it; the system drops it when the process ends, so a killed
/// run leaves no stale lock (the empty file stays).
public final class RunLock: Sendable {
    /// The open lock file; nil after `release()`.
    private let fd: Mutex<Int32?>

    /// Throws `RunLockError.busy` when another run holds the lock, `.cannotOpen` otherwise.
    public init(file: URL) throws {
        let fd = open(file.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RunLockError.cannotOpen }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            throw busy ? RunLockError.busy : RunLockError.cannotOpen
        }
        self.fd = Mutex(fd)
    }

    /// Drops the lock and closes the file. A second call does nothing: it never closes a file
    /// number that the process has given to another file since.
    public func release() {
        guard let fd = fd.withLock({ $0.take() }) else { return }
        flock(fd, LOCK_UN)
        close(fd)
    }
}

/// Why `DevicePairing` gives no token.
public enum DevicePairingError: Error, Equatable, Sendable {
    /// No device token for the server in the Keychain, and no invite.
    case needsInvite
    /// The server refused the invite (wrong, used, expired), or pairing is locked for a while.
    case inviteRejected
}

/// The device token of this Mac for one server: the one in the Keychain, or a new one from an
/// invite (paired once as `deviceName`, then kept in the Keychain for later runs). Says only fixed
/// lines and the server's device id (when it looks like one); never the token or the invite.
public struct DevicePairing: Sendable {
    /// The Keychain service of the device token (the account is the server key).
    public var service: String
    /// The device name the Mac pairs as.
    public var deviceName: String
    /// When to revoke the device, in the paired line ("when the import is done").
    public var revokeWhen: String
    public var secrets: any SecretStore
    public var say: @Sendable (String) -> Void

    public init(
        service: String, deviceName: String, revokeWhen: String, secrets: any SecretStore,
        say: @escaping @Sendable (String) -> Void
    ) {
        self.service = service
        self.deviceName = deviceName
        self.revokeWhen = revokeWhen
        self.secrets = secrets
        self.say = say
    }

    /// The token of `serverKey` from the Keychain, else one from pairing with `invite` through
    /// `pair` (called only then). `kept`: the token is in the Keychain for a later run. Throws
    /// `DevicePairingError` (no invite; the server refused it) and the other errors of `pair` and
    /// of the Keychain read.
    public func token(
        serverKey: String, invite: String?,
        pair: @Sendable (_ code: String, _ deviceName: String) async throws -> PairResult
    ) async throws -> (token: String, kept: Bool) {
        if let token = try secrets.read(service: service, account: serverKey), !token.isEmpty {
            if invite != nil { say("This Mac is already paired with this server: the invite is not used.") }
            return (token, true)
        }
        guard let invite else { throw DevicePairingError.needsInvite }
        let paired: PairResult
        do {
            paired = try await pair(invite, deviceName)
        } catch OpenJournalAPIError.invalidInvite, OpenJournalAPIError.pairingLocked {
            throw DevicePairingError.inviteRejected
        }
        var kept = true
        do {
            try secrets.write(paired.token, service: service, account: serverKey)
        } catch {
            kept = false
            say("The device token cannot be kept in the Keychain: a later run needs a new invite.")
        }
        // The id comes from the server: it is shown only when it looks like one.
        let id = paired.deviceId
        if Self.isShowableDeviceId(id) {
            say("Paired as the device \"\(deviceName)\" (id \(id)). Revoke it \(revokeWhen): openjournal revoke \(id)")
        } else {
            say("Paired as the device \"\(deviceName)\". Revoke it \(revokeWhen) (openjournal devices).")
        }
        return (paired.token, kept)
    }

    /// 1 to 64 ASCII letters, digits or "-".
    public static func isShowableDeviceId(_ id: String) -> Bool {
        (1...64).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}

/// The journal key from a recovery key typed at a hidden prompt.
public enum RecoveryKeyPrompt {
    public static let prompt = "Recovery key: "
    public static let typo = "That is not a recovery key: check for a typo."
    public static let wrongKey = "This recovery key does not open the journal on this server."
    public static let tries = 3

    /// Asks `readSecret(prompt)` at most `tries` times: a text that is not a recovery key says
    /// `typo`, a key that does not open `keyring` says `wrongKey`. Nil when no key opened it. Errors
    /// of `readSecret` (no terminal) are rethrown. Never says the typed text.
    public static func unlock(
        _ keyring: Keyring, readSecret: (_ prompt: String) throws -> String, say: (String) -> Void
    ) throws -> JournalKey? {
        for _ in 0..<tries {
            let text = try readSecret(prompt)
            let recovery: RecoveryKey
            do {
                recovery = try RecoveryKey(parsing: text)
            } catch {
                say(typo)
                continue
            }
            do {
                return try keyring.unwrap(with: recovery)
            } catch {
                say(wrongKey)
            }
        }
        return nil
    }
}
