import Foundation
import Observation
import OpenJournalCore

/// Settings › Sync: the OpenJournal server's and Immich's status.
///
/// The server's status follows the app's last sync (its error, its time). Immich is checked by `refresh()`: its
/// version, then an asset search with the stored key, through Immich's selector (read only). `refresh()` also keeps
/// which address each selector uses now, for "Home" and "Away". Nothing here logs the key.
@MainActor @Observable
final class SyncStatusModel {
    enum Server: Equatable {
        /// The last sync had no error: when it ended (nil before the first one), and whether the server's home
        /// address is in use.
        case synced(Date?, home: Bool)
        case offline
        case unpaired
    }

    enum Immich: Equatable {
        case checking
        case connected(home: Bool)
        case offline
        /// Immich answered, but refused the key (revoked, or without asset.read and asset.view).
        case keyRefused
        /// No Immich address or key.
        case notSetUp
    }

    private(set) var immich: Immich = .checking
    /// The server's home address is in use (read by `refresh()`).
    private var serverHome = false

    @ObservationIgnored private let model: AppModel
    /// The latest `refresh()`. An older one that ends later drops its result.
    @ObservationIgnored private var run = 0

    init(model: AppModel) {
        self.model = model
    }

    var server: Server {
        switch model.syncNote {
        case .unpaired: .unpaired
        case .offline: .offline
        case nil: .synced(model.lastSyncedAt, home: serverHome)
        }
    }

    /// Checks Immich with the stored key, then reads which address each selector uses now.
    func refresh() async {
        run += 1
        let current = run
        let result: Immich
        if let endpoint = model.immichStatusEndpoint() {
            do {
                _ = try await endpoint.perform { try await $0.serverVersion() }
                try await endpoint.perform { try await $0.checkAccess() }
                result = .connected(home: await endpoint.selector.isUsingHome)
            } catch ImmichError.unauthorized, ImmichError.forbidden {
                result = .keyRefused
            } catch {
                result = .offline
            }
        } else {
            result = .notSetUp
        }
        let home = await model.serverSelector?.isUsingHome ?? false
        guard current == run else { return }
        immich = result
        serverHome = home
    }

    /// "Synced 2 min ago · Home", "Not synced yet", "Offline", "Not paired". The time is relative to `now`, in the
    /// iPhone's language (`locale` is for tests).
    static func text(_ server: Server, now: Date, locale: Locale = .current) -> String {
        switch server {
        case .synced(nil, _):
            "Not synced yet"
        case .synced(let date?, let home):
            "Synced \(relative(date, now: now, locale: locale)) · \(home ? "Home" : "Away")"
        case .offline:
            "Offline"
        case .unpaired:
            "Not paired"
        }
    }

    static func text(_ immich: Immich) -> String {
        switch immich {
        case .checking: "Checking…"
        case .connected(let home): home ? "Connected · Home" : "Connected · Away"
        case .offline: "Offline"
        case .keyRefused: "Key refused"
        case .notSetUp: "Not set up"
        }
    }

    /// "now", "2 min ago", "yesterday". A time after `now` (the clock went back) reads as `now`.
    private static func relative(_ date: Date, now: Date, locale: Locale) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: min(date, now), relativeTo: now)
    }
}
