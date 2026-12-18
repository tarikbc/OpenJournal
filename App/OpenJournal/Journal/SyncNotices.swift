import Foundation
import OpenJournalCore

/// A sync mark on an entry's card and in its reading view.
enum EntryBadge: String, Equatable {
    /// The entry is a copy kept after a sync conflict (`Entry.conflictOf` is set).
    case conflictCopy = "Conflict copy"
    /// The last sync tried to send this version and the server refused it. Each sync tries again.
    case notSent = "Not sent"
    /// A local edit that the next sync sends.
    case notSynced = "Not synced"

    var systemImage: String {
        switch self {
        case .conflictCopy: "square.on.square"
        case .notSent: "exclamationmark.icloud"
        case .notSynced: "arrow.triangle.2.circlepath"
        }
    }
}

/// What the sync has to tell: conflict copies the last sync made, entries this iPhone cannot open, and entries the
/// last sync could not send. The notices hold counts and ids only, never entry text.
///
/// The timeline shows `timelineLines` with its sync note; Settings › Sync shows `settingsLines`; cards and the
/// reading view show `badges(for:unsyncedIDs:notSent:)`.
struct SyncNotices: Equatable {
    /// Conflict copies made by the last sync (`SyncReport.conflictCopies`). A later sync with no new conflict clears
    /// it.
    let conflictCopies: Int
    /// Stored entries that do not open (`JournalRepository.unreadableCount`), for as long as they stay so.
    let unreadable: Int
    /// Entries the last sync did not send (`SyncReport.rejected`). Each sync tries again.
    let notSent: Set<UUID>

    /// The help under the line of 2 or more entries that do not open.
    static let unreadableHelp = """
        They were saved by a newer OpenJournal or with another journal key. Update the app, or check your recovery key.
        """
    /// The help under the line of exactly 1 entry that does not open.
    static let unreadableHelpOne = """
        It was saved by a newer OpenJournal or with another journal key. Update the app, or check your recovery key.
        """

    /// "1 entry changed on two devices. Both versions are kept.", then "2 entries cannot be opened on this iPhone.
    /// They stay saved.". A count of 0 shows no line.
    var timelineLines: [String] {
        [conflictLine, unreadableLine].compactMap { $0 }
    }

    /// The timeline's lines, the help under the unreadable line, then "2 entries were not sent. OpenJournal tries
    /// again at each sync.".
    var settingsLines: [String] {
        var lines: [String] = []
        if let conflictLine { lines.append(conflictLine) }
        if let unreadableLine {
            lines += [unreadableLine, unreadable == 1 ? Self.unreadableHelpOne : Self.unreadableHelp]
        }
        if let notSentLine { lines.append(notSentLine) }
        return lines
    }

    /// "Conflict copy" for a copy, then "Not sent" for an unsynced entry the last sync did not send, else "Not synced"
    /// for an unsynced entry. Never both "Not sent" and "Not synced".
    static func badges(for entry: Entry, unsyncedIDs: Set<UUID>, notSent: Set<UUID>) -> [EntryBadge] {
        var badges: [EntryBadge] = []
        if entry.conflictOf != nil { badges.append(.conflictCopy) }
        if unsyncedIDs.contains(entry.id) { badges.append(notSent.contains(entry.id) ? .notSent : .notSynced) }
        return badges
    }

    private var conflictLine: String? {
        switch conflictCopies {
        case ..<1: nil
        case 1: "1 entry changed on two devices. Both versions are kept."
        case let count: "\(count) entries changed on two devices. Both versions are kept."
        }
    }

    private var unreadableLine: String? {
        switch unreadable {
        case ..<1: nil
        case 1: "1 entry cannot be opened on this iPhone. It stays saved."
        case let count: "\(count) entries cannot be opened on this iPhone. They stay saved."
        }
    }

    private var notSentLine: String? {
        switch notSent.count {
        case 0: nil
        case 1: "1 entry was not sent. OpenJournal tries again at each sync."
        case let count: "\(count) entries were not sent. OpenJournal tries again at each sync."
        }
    }
}

extension SyncNotices {
    /// The notices of the open journal now: its last sync and what its last load found.
    @MainActor init(repository: JournalRepository) {
        self.init(
            conflictCopies: repository.lastSync?.conflictCopies.count ?? 0, unreadable: repository.unreadableCount,
            notSent: Set(repository.lastSync?.rejected ?? []))
    }
}
