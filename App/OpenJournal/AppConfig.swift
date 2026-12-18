import Foundation
import OpenJournalCore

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

    /// The server address on the home network (optional). `serverURL` is the away address, used everywhere else.
    var serverHomeURL: URL? {
        get { defaults.string(forKey: "oj.serverHomeURL").flatMap(URL.init(string:)) }
        set { defaults.set(newValue?.absoluteString, forKey: "oj.serverHomeURL") }
    }

    /// The Immich address on the home network (optional). `immichURL` is the away address.
    var immichHomeURL: URL? {
        get { defaults.string(forKey: "oj.immichHomeURL").flatMap(URL.init(string:)) }
        set { defaults.set(newValue?.absoluteString, forKey: "oj.immichHomeURL") }
    }

    var deviceId: String? {
        get { defaults.string(forKey: "oj.deviceId") }
        set { defaults.set(newValue, forKey: "oj.deviceId") }
    }

    var lockAfter: TimeInterval {
        get { defaults.object(forKey: "oj.lockAfter") as? TimeInterval ?? 60 }
        set { defaults.set(newValue, forKey: "oj.lockAfter") }
    }

    /// The chosen first day of the journaling habit ("yyyy-MM-dd"); nil = automatic (`HabitStats.automaticStart`).
    /// A stored value that is not a day reads as nil, and setting one stores nothing.
    var habitStart: String? {
        get { defaults.string(forKey: "oj.habitStart").flatMap { CalendarDay($0)?.text } }
        set { defaults.set(newValue.flatMap { CalendarDay($0)?.text }, forKey: "oj.habitStart") }
    }

    /// Server URL, device token and journal key are all present.
    func isSetUp(vault: KeyVault) -> Bool {
        guard serverURL != nil else { return false }
        guard let token = try? vault.secret(.deviceToken), !token.isEmpty else { return false }
        return vault.hasJournalKey()
    }
}
