import Foundation
import Observation
import OpenJournalCore

/// Settings › Journal › Export as Markdown: the entries as Markdown files (`MarkdownExport`) in one zip for the share
/// sheet.
///
/// The plain text exists only while the journal is open, and only in this export's own folder
/// (`<directory>/oj-export-<uuid>`, file protection `.complete`). The files are written off the main actor, zipped,
/// and the plain folder is deleted as soon as the zip exists. The zip is deleted when the share sheet ends
/// (`finished()`), and by `sweep(in:)` on every lock and at launch; at launch `sweepSystemZips(in:)` also deletes the
/// system's temporary zip that a stopped app left. A lock while the export runs stops it (`finished()`), and nothing
/// is left. Media are Immich links; nothing is downloaded. Nothing here logs entry text, names or paths.
@MainActor @Observable
final class ExportModel {
    enum State: Equatable {
        case idle, preparing, ready(URL), failed
    }

    private(set) var state: State = .idle

    /// The start of every export folder's name: `sweep(in:)` deletes what starts with it.
    static let folderPrefix = "oj-export-"

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let pause: @Sendable () async throws -> Void
    /// The running export's work off the main actor.
    @ObservationIgnored private var work: Task<URL, Error>?
    /// The folder of the running or ready export.
    @ObservationIgnored private var folder: URL?

    /// `now`: the app's clock, for the journal day in the zip's name. `pause` runs off the main actor after the plain
    /// files are written and before the zip (tests and the demo journal hold or fail the export there).
    init(
        directory: URL = FileManager.default.temporaryDirectory, now: @escaping () -> Date = Date.init,
        pause: @escaping @Sendable () async throws -> Void = {}
    ) {
        self.directory = directory
        self.now = now
        self.pause = pause
    }

    /// Writes `entries` as Markdown files, zips them as "OpenJournal-export-<journal today>.zip", and deletes the plain
    /// files. Ends `.ready` with the zip, `.failed` with nothing left, or `.idle` when `finished()` stopped it. A zip
    /// from before is deleted first. Nothing happens while an export runs.
    func prepare(entries: [Entry], immichURL: URL?) async {
        guard state != .preparing else { return }
        finished()
        let day = EntryDay.journalDay(for: now())
        let folder = directory.appendingPathComponent(Self.folderPrefix + UUID().uuidString, isDirectory: true)
        let pause = self.pause
        let work = Task.detached(priority: .userInitiated) {
            try await ExportArchive.make(entries: entries, immichURL: immichURL, day: day, in: folder, pause: pause)
        }
        self.work = work
        self.folder = folder
        state = .preparing
        let result = await withTaskCancellationHandler {
            await work.result
        } onCancel: {
            work.cancel()
        }
        // `finished()` stopped it (a lock, the end of Settings): whatever it made goes, and the state stays idle.
        guard self.work == work else {
            ExportArchive.remove(folder)
            return
        }
        self.work = nil
        switch result {
        case .success(let zip):
            state = .ready(zip)
        case .failure:
            ExportArchive.remove(folder)
            self.folder = nil
            state = Task.isCancelled ? .idle : .failed
        }
    }

    /// The export is over (the share sheet ended, Settings closed, the journal locked): a running export stops, and its
    /// files and its zip are deleted.
    func finished() {
        work?.cancel()
        work = nil
        if let folder { ExportArchive.remove(folder) }
        folder = nil
        state = .idle
    }

    /// Deletes every export folder in `directory` (`folderPrefix`), with the zips and any plain files in them. Other
    /// files stay.
    static func sweep(in directory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(folderPrefix) {
            ExportArchive.remove(directory.appendingPathComponent(name, isDirectory: true))
        }
    }

    /// The start of the name of the system's temporary zip (`NSFileCoordinator`, `.forUploading`).
    static let systemZipPrefix = "CoordinatedZipFile"

    /// Deletes what the system's zip left in `directory` (`systemZipPrefix`): the system deletes it when the zip step
    /// ends, so only an app that was stopped in that step leaves it. Run at launch only: a sweep while the app runs
    /// could delete the zip of an export that is being made. Other files stay.
    static func sweepSystemZips(in directory: URL = FileManager.default.temporaryDirectory) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(systemZipPrefix) {
            ExportArchive.remove(directory.appendingPathComponent(name))
        }
    }
}

/// The export's files on disk, off the main actor: the Markdown files in a plain folder, its zip, then no plain folder.
private enum ExportArchive {
    /// Makes `<folder>/OpenJournal-export-<day>.zip` holding the folder `OpenJournal-export-<day>` of Markdown files.
    /// On any error or cancellation, `folder` is deleted and the error is thrown.
    static func make(
        entries: [Entry], immichURL: URL?, day: String, in folder: URL, pause: @Sendable () async throws -> Void
    ) async throws -> URL {
        let files = FileManager.default
        let name = "OpenJournal-export-\(day)"
        let plain = folder.appendingPathComponent(name, isDirectory: true)
        let zip = folder.appendingPathComponent("\(name).zip")
        do {
            try files.createDirectory(
                at: plain, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
            for file in MarkdownExport.files(for: entries, immichURL: immichURL) {
                try Task.checkCancellation()
                try Data(file.text.utf8).write(
                    to: plain.appendingPathComponent(file.name),
                    options: [.withoutOverwriting, .completeFileProtection])
            }
            try await pause()
            try Task.checkCancellation()
            try zipFolder(plain, to: zip)
            try files.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: zip.path)
            try files.removeItem(at: plain)
            try Task.checkCancellation()
            return zip
        } catch {
            remove(folder)
            throw error
        }
    }

    /// Zips `folder` (the system's zip for sharing a folder) and moves the zip to `zip` before the system deletes it.
    private static func zipFolder(_ folder: URL, to zip: URL) throws {
        var coordinationError: NSError?
        var moveError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinationError) {
            temporary in
            do {
                try FileManager.default.moveItem(at: temporary, to: zip)
            } catch {
                moveError = error
            }
        }
        if let error = coordinationError ?? moveError { throw error }
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
