import Foundation
import OpenJournalCore

/// A small plain file for the bedtime check (`BedtimeCheck`, run by the "Check today's journal" action) and the
/// widgets (`JournalGlance`): the journal days with an entry in the last 7 days, the last journal day the check
/// reminded, and the current streak with the journal day it was computed for. It holds no entry content: no text,
/// title, place, photo, time or id. Only "this journal day has an entry" and one number, the streak.
///
/// The app writes it while the journal is open (`AppModel.entriesChanged()`); the check and the widgets read it without
/// the journal key, which opens only with Face ID. The lock never deletes it: the check and the widgets must work while
/// the journal is locked.
///
/// The file is `marker.json` in `Library/Application Support/OpenJournal-reminders` of the App Group container
/// (`group.<bundle id>`, shared by the app and the widget extension): outside the journal's store folder (so
/// `LocalStore.holdsData` never sees it) and outside the iPhone backup. Without the App Group (no entitlement) it stays
/// in the app's own `Application Support/OpenJournal-reminders`, where it was before the widgets (`legacyDirectory`).
/// Its data protection is `completeUntilFirstUserAuthentication`, the strongest class that the check can still read:
/// the check runs when Sleep Focus turns on, usually with the iPhone locked, and `complete` hides the file while the
/// iPhone is locked. A missing or unreadable file reads as empty ("no entry known").
struct HabitMarker: Sendable {
    struct Content: Codable, Equatable, Sendable {
        /// Journal days ("yyyy-MM-dd") with an entry, from `streakEnd` − 6 through `streakEnd`, oldest first.
        var days: [String]
        /// The last journal day the bedtime check sent a reminder for.
        var lastNudgedDay: String?
        /// The current streak as the app computed it on `streakEnd` (`HabitStats.currentStreak`: the days in a row with
        /// an entry up to that day, or up to the day before while that day had no entry). Nil before the widgets.
        var streak: Int?
        /// The journal day ("yyyy-MM-dd") the app last wrote `days` and `streak` for.
        var streakEnd: String?

        static let empty = Content(days: [], lastNudgedDay: nil)
    }

    static let fileName = "marker.json"
    static let folderName = "OpenJournal-reminders"
    /// Today and the 6 days before it.
    static let keptDays = 7
    /// The Info.plist key with the App Group identifier (`group.$(OJ_BUNDLE_ID)`, also in the app's and the widget
    /// extension's entitlements).
    static let appGroupKey = "OJAppGroup"

    /// The App Group of this process, from its Info.plist.
    static var appGroupID: String? {
        Bundle.main.object(forInfoDictionaryKey: appGroupKey) as? String
    }

    /// The marker folder in the App Group container; nil when this process has no App Group container.
    static var sharedDirectory: URL? {
        guard let id = appGroupID,
            let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
        else { return nil }
        return container.appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    /// Where the app kept the marker before the widgets: its own `Application Support`.
    static var legacyDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(folderName, isDirectory: true)
    }

    /// The App Group folder, else the app's own folder.
    static var defaultDirectory: URL { sharedDirectory ?? legacyDirectory }

    /// The app's marker (the app and the bedtime check): in `defaultDirectory`, after a marker from `legacyDirectory`
    /// moved there (`migrate(from:)`).
    static func app() -> HabitMarker {
        let marker = HabitMarker()
        marker.migrate(from: legacyDirectory)
        return marker
    }

    /// The widgets' marker: in the App Group only. Nil without it (the extension's own folder never has the marker).
    static func shared() -> HabitMarker? {
        sharedDirectory.map { HabitMarker(directory: $0) }
    }

    /// One read-change-write at a time in this process: the app (after a change of the entries) and the action (after
    /// a reminder) both write the file. The widget extension only reads; each write is atomic.
    private static let lock = NSLock()

    let directory: URL

    init(directory: URL = HabitMarker.defaultDirectory) {
        self.directory = directory
    }

    var fileURL: URL { directory.appendingPathComponent(Self.fileName, isDirectory: false) }

    /// What the file holds; `.empty` when it is missing or unreadable.
    func read() -> Content {
        Self.lock.withLock { readFile() }
    }

    /// What the file holds, for a widget: `.empty` when it is missing; nil when it is there but cannot be read now
    /// (before the first unlock after a restart) or is broken. A widget then shows no facts rather than wrong ones.
    func readIfAvailable() -> Content? {
        Self.lock.withLock {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return .empty }
            guard let data = try? Data(contentsOf: fileURL) else { return nil }
            return try? JSONDecoder().decode(Content.self, from: data)
        }
    }

    /// Stores the days of `daysWithEntries` from `today` − 6 through `today` (other days and strings that are not days
    /// are left out) and keeps `lastNudgedDay`. With `streak`, also stores it, with `today` as `streakEnd`. Writes
    /// nothing when that is already stored; returns true when it wrote.
    @discardableResult
    func update(daysWithEntries: Set<String>, today: String, streak: Int? = nil) throws -> Bool {
        try Self.lock.withLock {
            var content = readFile()
            content.days = Self.window(daysWithEntries, today: today)
            if let streak {
                content.streak = max(0, streak)
                content.streakEnd = CalendarDay(today)?.text
            }
            return try write(content)
        }
    }

    /// Stores `day` as the last journal day the bedtime check reminded; keeps the days.
    func setLastNudged(_ day: String) throws {
        try Self.lock.withLock {
            var content = readFile()
            content.lastNudgedDay = day
            try write(content)
        }
    }

    /// Moves the marker from `old` (the folder before the widgets) to this marker's folder, then deletes the old file.
    /// A marker already in this folder (the app wrote it while the old file could not be read yet) keeps its days and
    /// streak, and gets the old reminded day when that is later: the bedtime check still reminds once a day. An old
    /// file that cannot be read now (before the first unlock after a restart) stays for a later try, and so does one
    /// whose content cannot be written here; a broken one goes (it reads as empty anyway). Does nothing when `old` is
    /// this folder or holds no marker.
    func migrate(from old: URL) {
        let fm = FileManager.default
        let oldFile = old.appendingPathComponent(Self.fileName, isDirectory: false)
        guard old.standardizedFileURL.path != directory.standardizedFileURL.path, fm.fileExists(atPath: oldFile.path)
        else { return }
        Self.lock.withLock {
            guard let oldData = try? Data(contentsOf: oldFile) else { return }
            if let oldContent = try? JSONDecoder().decode(Content.self, from: oldData) {
                var content = oldContent
                if fm.fileExists(atPath: fileURL.path) {
                    // The marker here cannot be read now either: try again later, never overwrite it.
                    guard let data = try? Data(contentsOf: fileURL) else { return }
                    if let current = try? JSONDecoder().decode(Content.self, from: data) {
                        content = current
                        if let day = oldContent.lastNudgedDay, content.lastNudgedDay.map({ $0 < day }) ?? true {
                            content.lastNudgedDay = day
                        }
                    }
                }
                guard (try? write(content)) != nil else { return }
            }
            try? fm.removeItem(at: oldFile)
            // The old folder held only the marker.
            if (try? fm.contentsOfDirectory(atPath: old.path))?.isEmpty == true { try? fm.removeItem(at: old) }
        }
    }

    /// The days of `days` in [`today` − 6, `today`], sorted.
    static func window(_ days: Set<String>, today: String) -> [String] {
        guard let end = CalendarDay(today) else { return [] }
        let start = end.adding(days: -(keptDays - 1))
        return days.compactMap(CalendarDay.init).filter { $0 >= start && $0 <= end }.sorted().map(\.text)
    }

    // MARK: File

    private func readFile() -> Content {
        guard let data = try? Data(contentsOf: fileURL),
            let content = try? JSONDecoder().decode(Content.self, from: data)
        else { return .empty }
        return content
    }

    /// Returns false (and writes nothing) when `content` is already stored.
    @discardableResult
    private func write(_ content: Content) throws -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path), readFile() == content { return false }
        try fm.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = directory
        try folder.setResourceValues(values)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(content).write(
            to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // An atomic write makes a new file: mark it again.
        var file = fileURL
        try file.setResourceValues(values)
        return true
    }
}
