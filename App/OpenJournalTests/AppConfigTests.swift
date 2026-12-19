import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

struct AppConfigTests {
    @Test func homeAddressesPersist() throws {
        let suite = "AppConfigTests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try #require(UserDefaults(suiteName: suite))
        var config = AppConfig(defaults: defaults)
        config.serverURL = URL(string: "https://journal.example.com")
        config.immichURL = URL(string: "https://photos.example.com")
        #expect(config.serverHomeURL == nil)
        #expect(config.immichHomeURL == nil)

        config.serverHomeURL = URL(string: "http://journal.local:8097")
        config.immichHomeURL = URL(string: "http://192.168.1.20:2283")
        let again = AppConfig(defaults: try #require(UserDefaults(suiteName: suite)))
        #expect(again.serverHomeURL == URL(string: "http://journal.local:8097"))
        #expect(again.immichHomeURL == URL(string: "http://192.168.1.20:2283"))
        #expect(defaults.string(forKey: "oj.serverHomeURL") == "http://journal.local:8097")
        #expect(defaults.string(forKey: "oj.immichHomeURL") == "http://192.168.1.20:2283")
        // The away addresses stay as they were.
        #expect(again.serverURL == URL(string: "https://journal.example.com"))
        #expect(again.immichURL == URL(string: "https://photos.example.com"))

        config.serverHomeURL = nil
        config.immichHomeURL = nil
        #expect(defaults.object(forKey: "oj.serverHomeURL") == nil)
        #expect(defaults.object(forKey: "oj.immichHomeURL") == nil)
        #expect(AppConfig(defaults: defaults).serverHomeURL == nil)
    }

    /// "Save moods to Apple Health" is off by default; it is one plain flag under `oj.moodToHealth`.
    @Test func moodToHealthIsOffByDefault() throws {
        let suite = "AppConfigTests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try #require(UserDefaults(suiteName: suite))
        var config = AppConfig(defaults: defaults)
        #expect(!config.moodToHealth)
        config.moodToHealth = true
        #expect(AppConfig(defaults: defaults).moodToHealth)
        #expect(defaults.object(forKey: "oj.moodToHealth") as? Bool == true)
        config.moodToHealth = false
        #expect(!AppConfig(defaults: defaults).moodToHealth)
    }

    /// The keyring copy is the server's JSON under `oj.keyring`; a stored value that is not a keyring reads as nil.
    @Test func cachedKeyringPersists() throws {
        let suite = "AppConfigTests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try #require(UserDefaults(suiteName: suite))
        var config = AppConfig(defaults: defaults)
        #expect(config.cachedKeyring == nil)
        let keyring = Keyring(keyVersion: 1, wrapped: Data([1, 2, 3]))
        config.cachedKeyring = keyring
        #expect(AppConfig(defaults: defaults).cachedKeyring == keyring)
        let json = try #require(defaults.data(forKey: "oj.keyring"))
        #expect(try JSONDecoder().decode(Keyring.self, from: json) == keyring)
        defaults.set(Data("not a keyring".utf8), forKey: "oj.keyring")
        #expect(config.cachedKeyring == nil)
        config.cachedKeyring = nil
        #expect(defaults.object(forKey: "oj.keyring") == nil)
    }

    /// Plain HTTP is allowed to local hosts only; every other load keeps the App Transport Security defaults.
    @Test func infoPlistAllowsLocalNetworkingOnly() throws {
        let info = try #require(Bundle.main.infoDictionary)
        let ats = try #require(info["NSAppTransportSecurity"] as? [String: Any])
        #expect(ats["NSAllowsLocalNetworking"] as? Bool == true)
        #expect(Set(ats.keys) == ["NSAllowsLocalNetworking"])
        #expect(
            info["NSLocalNetworkUsageDescription"] as? String
                == "OpenJournal connects to your server and Immich on your home network.")
    }

    @Test func infoPlistExplainsPhotoAccess() throws {
        let info = try #require(Bundle.main.infoDictionary)
        #expect(
            info["NSPhotoLibraryUsageDescription"] as? String
                == "OpenJournal shows your recent photos so you can add them to an entry. It never uploads them.")
    }

    /// Health: what the card reads (moods too), and the mood check-in's write.
    @Test func infoPlistExplainsHealthAccess() throws {
        let info = try #require(Bundle.main.infoDictionary)
        #expect(
            info["NSHealthShareUsageDescription"] as? String
                == "OpenJournal shows your sleep, heart, mood, movement and workouts for the day you write about. "
                + "Health data stays on this iPhone. Only what you add goes into an entry, encrypted.")
        #expect(
            info["NSHealthUpdateUsageDescription"] as? String
                == "OpenJournal saves the moods you check in to Apple Health when you turn this on in Settings.")
    }

    @Test func infoPlistExplainsLocationAndStopsTheLimitedAccessAlert() throws {
        let info = try #require(Bundle.main.infoDictionary)
        #expect(
            info["NSLocationWhenInUseUsageDescription"] as? String
                == "OpenJournal adds your current place to an entry when you ask.")
        // With limited photo access, iOS never asks by itself; Today's photos offers "Choose more photos".
        #expect(info["PHPhotoLibraryPreventAutomaticLimitedAccessAlert"] as? Bool == true)
    }
}
