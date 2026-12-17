import Foundation

/// Non-secret settings in UserDefaults. Secrets live in the Keychain only.
struct AppConfig {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var serverURL: URL? {
        get { defaults.string(forKey: "oj.serverURL").flatMap(URL.init(string:)) }
        set { defaults.set(newValue?.absoluteString, forKey: "oj.serverURL") }
    }

    var immichURL: URL? {
        get { defaults.string(forKey: "oj.immichURL").flatMap(URL.init(string:)) }
        set { defaults.set(newValue?.absoluteString, forKey: "oj.immichURL") }
    }

    var deviceId: String? {
        get { defaults.string(forKey: "oj.deviceId") }
        set { defaults.set(newValue, forKey: "oj.deviceId") }
    }

    var lockAfter: TimeInterval {
        get { defaults.object(forKey: "oj.lockAfter") as? TimeInterval ?? 60 }
        set { defaults.set(newValue, forKey: "oj.lockAfter") }
    }

    /// Server URL, device token and journal key are all present.
    func isSetUp(vault: KeyVault) -> Bool {
        guard serverURL != nil else { return false }
        guard let token = try? vault.secret(.deviceToken), !token.isEmpty else { return false }
        return vault.hasJournalKey()
    }
}
