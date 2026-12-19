import Foundation
import OpenJournalCore
import SwiftUI

/// Settings › Journal › Appearance. "Same as iPhone" follows the iPhone's light or dark mode.
enum Appearance: String, CaseIterable, Sendable {
    case system, light, dark

    /// The scheme the app asks for; nil follows the iPhone.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

/// Settings › Journal › Your day: the editor's "Your day" card. Not asked until the user taps "Show my day" or "Not
/// now" on the card, or sets the switch in Settings.
enum YourDayChoice: String, Sendable {
    case notAsked, on, off
}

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

    /// Light, dark, or the iPhone's mode (the default). A stored value that is not an appearance reads as the default.
    var appearance: Appearance {
        get { defaults.string(forKey: "oj.appearance").flatMap(Appearance.init(rawValue:)) ?? .system }
        set { defaults.set(newValue.rawValue, forKey: "oj.appearance") }
    }

    /// The "Your day" card: not asked (the default), on or off. A stored value that is not a choice reads as the
    /// default. One of the card's two plain flags: nothing the card reads is ever stored.
    var yourDay: YourDayChoice {
        get { defaults.string(forKey: "oj.yourDay").flatMap(YourDayChoice.init(rawValue:)) ?? .notAsked }
        set { defaults.set(newValue.rawValue, forKey: "oj.yourDay") }
    }

    /// The "Your day" card is expanded (the default) or collapsed, for every entry. The card's other flag.
    var yourDayExpanded: Bool {
        get { defaults.object(forKey: "oj.yourDayExpanded") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "oj.yourDayExpanded") }
    }

    /// Settings › Your day › "Save moods to Apple Health": off by default. On, the editor writes each mood check-in
    /// saved with Done to Apple Health as State of Mind. A plain flag: no mood is ever stored here.
    var moodToHealth: Bool {
        get { defaults.bool(forKey: "oj.moodToHealth") }
        set { defaults.set(newValue, forKey: "oj.moodToHealth") }
    }

    /// Settings › Journal › Templates: the id of the template a new entry starts with; nil = Topics. Only the id,
    /// never a template's name or text (those live in the sealed templates file, `TemplatesModel`). A stored value that
    /// is not an id reads as nil.
    var defaultTemplateID: UUID? {
        get { defaults.string(forKey: "oj.defaultTemplate").flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: "oj.defaultTemplate") }
    }

    /// The chosen first day of the journaling habit ("yyyy-MM-dd"); nil = automatic (`HabitStats.automaticStart`).
    /// A stored value that is not a day reads as nil, and setting one stores nothing.
    var habitStart: String? {
        get { defaults.string(forKey: "oj.habitStart").flatMap { CalendarDay($0)?.text } }
        set { defaults.set(newValue.flatMap { CalendarDay($0)?.text }, forKey: "oj.habitStart") }
    }

    /// The daily reminder: off by default, at 22:30 (1350 minutes after midnight). A stored time that is not a time of
    /// day reads as 22:30.
    var reminderSettings: ReminderSettings {
        get {
            ReminderSettings(
                dailyEnabled: defaults.bool(forKey: "oj.reminder.daily"),
                minutes: ReminderSettings.clamped(
                    (defaults.object(forKey: "oj.reminder.minutes") as? Int) ?? ReminderSettings.defaultMinutes))
        }
        set {
            defaults.set(newValue.dailyEnabled, forKey: "oj.reminder.daily")
            defaults.set(ReminderSettings.clamped(newValue.minutes), forKey: "oj.reminder.minutes")
        }
    }

    /// This iPhone's copy of the keyring (the journal key wrapped with the recovery key), as the server had it, in the
    /// server's JSON. It is not secret: only the recovery key opens it (`KeyringKeeper`). Never the journal key or the
    /// recovery key. A stored value that is not a keyring reads as nil.
    var cachedKeyring: Keyring? {
        get { defaults.data(forKey: "oj.keyring").flatMap { try? JSONDecoder().decode(Keyring.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "oj.keyring") }
    }

    /// Server URL, device token and journal key are all present.
    func isSetUp(vault: KeyVault) -> Bool {
        guard serverURL != nil else { return false }
        guard let token = try? vault.secret(.deviceToken), !token.isEmpty else { return false }
        return vault.hasJournalKey()
    }
}
