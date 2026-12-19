import Foundation
import OpenJournalCore

/// A small plain file for the bedtime check (`BedtimeCheck`, run by the "Check today's journal" action): which of
/// yesterday, today and tomorrow have an entry, and the last journal day the check reminded. It holds no entry
/// content: no text, title, place, time or id. Only "this journal day has an entry", for as few days as the check
/// needs: the file is not encrypted.
///
/// The app writes it while the journal is open (`AppModel.entriesChanged()`); the check reads it without the journal
/// key, which opens only with Face ID. The lock never deletes it: the check must work while the journal is locked.
///
/// The file is `marker.json` in `Application Support/OpenJournal-reminders`: outside the journal's store folder (so
/// `LocalStore.holdsData` never sees it) and outside the iPhone backup. Its data protection is
/// `completeUntilFirstUserAuthentication`, the strongest class that the check can still read: the check runs when
/// Sleep Focus turns on, usually with the iPhone locked, and `complete` hides the file while the iPhone is locked.
/// A missing or unreadable file reads as empty ("no entry known").
struct HabitMarker: Sendable {
    struct Content: Codable, Equatable, Sendable {
        /// Journal days ("yyyy-MM-dd") with an entry, from today − 1 through today + 1, oldest first.
        var days: [String]
        /// The last journal day the bedtime check sent a reminder for.
        var lastNudgedDay: String?

        static let empty = Content(days: [], lastNudgedDay: nil)
    }

    static let fileName = "marker.json"
    /// The days kept around today, on each side. The check reads today; the day before and after cover a clock or
    /// time zone change between the app's write and the check.
    static let keptDaysAround = 1

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("OpenJournal-reminders", isDirectory: true)
    }

    /// One read-change-write at a time in this process: the app (after a change of the entries) and the action (after
    /// a reminder) both write the file.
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

    /// Stores the days of `daysWithEntries` from `today` − 1 through `today` + 1 (other days and strings that are not
    /// days are left out) and keeps `lastNudgedDay`. Writes nothing when that is already stored.
    func update(daysWithEntries: Set<String>, today: String) throws {
        try Self.lock.withLock {
            var content = readFile()
            content.days = Self.window(daysWithEntries, today: today)
            try write(content)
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

    /// The days of `days` in [`today` − 1, `today` + 1], sorted.
    static func window(_ days: Set<String>, today: String) -> [String] {
        guard let day = CalendarDay(today) else { return [] }
        let start = day.adding(days: -keptDaysAround)
        let end = day.adding(days: keptDaysAround)
        return days.compactMap(CalendarDay.init).filter { $0 >= start && $0 <= end }.sorted().map(\.text)
    }

    // MARK: File

    private func readFile() -> Content {
        guard let data = try? Data(contentsOf: fileURL),
            let content = try? JSONDecoder().decode(Content.self, from: data)
        else { return .empty }
        return content
    }

    private func write(_ content: Content) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: fileURL.path), readFile() == content { return }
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
    }
}
