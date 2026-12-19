import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// Settings › Export as Markdown: the entries go to Markdown files, the files to one zip, and the plain folder goes at
/// once. The zip goes when the share sheet ends, when the journal locks, and at launch. A lock while the export runs
/// stops it and leaves nothing on disk.
@MainActor
struct ExportModelTests {
    private func entry(_ id: String, day: String, title: String) -> Entry {
        let written = Date(timeIntervalSince1970: 1_797_516_309)
        return Entry(
            id: UUID(uuidString: id)!, day: day, timeZone: "America/Sao_Paulo", createdAt: written,
            updatedAt: written, title: title, body: "Made-up text.",
            media: [MediaRef(link: .immich(assetId: "asset-1"), type: .photo)])
    }

    private var entries: [Entry] {
        [
            entry("1A2B3C4D-0000-0000-0000-000000000001", day: "2026-12-18", title: "Beach"),
            entry("2B3C4D5E-0000-0000-0000-000000000002", day: "2026-12-17", title: "Rain"),
        ]
    }

    /// 02:00 on 2 March 2027 on this iPhone's clock: journal day 1 March (the day ends at 05:00), not the real today.
    private func afterMidnight() throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return try #require(calendar.date(from: DateComponents(year: 2027, month: 3, day: 2, hour: 2)))
    }

    /// Every file and folder under `url`, as paths relative to it.
    private func tree(_ url: URL) -> [String] {
        let base = url.resolvingSymlinksInPath().path
        let found = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)?.allObjects ?? []
        return found.compactMap { ($0 as? URL)?.resolvingSymlinksInPath().path }
            .map { String($0.dropFirst(base.count + 1)) }.sorted()
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// A folder named as an export's, with a file in it: what an export left behind.
    private func leftover(in directory: URL) throws -> URL {
        let folder = directory.appendingPathComponent("oj-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("# Made-up".utf8).write(to: folder.appendingPathComponent("2026-12-18-1a2b3c4d.md"))
        return folder
    }

    /// A set-up app with an in-memory server, its store and its exports in `folder`.
    private func appModel(
        _ folder: TemporaryFolder, marker: HabitMarker, exportPause: @escaping @Sendable () async throws -> Void = {}
    ) throws -> AppModel {
        let vault = MemoryVault()
        try vault.storeJournalKey(.generate())
        try vault.store("token", for: .deviceToken)
        try vault.store("immich", for: .immichAPIKey)
        let defaults = try #require(UserDefaults(suiteName: "ExportModelTests-\(UUID().uuidString)"))
        var config = AppConfig(defaults: defaults)
        config.serverURL = URL(string: "https://journal.example.test")
        config.immichURL = URL(string: "https://immich.example.test")
        let api = InMemoryJournalAPI()
        return AppModel(
            vault: vault, config: config, storeDirectory: folder.url.appendingPathComponent("store"),
            makeAPI: { _, _ in api }, makeKeyringServer: { _, _ in api }, notificationCenter: NotificationCenter(),
            notifications: FakeNotifications(), marker: marker,
            exportDirectory: folder.url.appendingPathComponent("exports", isDirectory: true), exportPause: exportPause,
            moodInferrer: nil)
    }

    @Test func exportMakesZip() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let now = try afterMidnight()
        let model = ExportModel(directory: folder.url, now: { now })
        #expect(model.state == .idle)
        await model.prepare(entries: entries, immichURL: URL(string: "https://immich.example.test"))
        guard case .ready(let zip) = model.state else {
            Issue.record("not ready: \(model.state)")
            return
        }
        // Named for the journal day on the app's clock, inside the export's own folder.
        #expect(zip.lastPathComponent == "OpenJournal-export-2027-03-01.zip")
        #expect(zip.deletingLastPathComponent().lastPathComponent.hasPrefix("oj-export-"))
        let data = try Data(contentsOf: zip)
        #expect(Array(data.prefix(4)) == [0x50, 0x4B, 0x03, 0x04])
        // One file per entry, in the zip's folder.
        for file in MarkdownExport.files(for: entries, immichURL: URL(string: "https://immich.example.test")) {
            #expect(data.range(of: Data("OpenJournal-export-2027-03-01/\(file.name)".utf8)) != nil)
        }
        // The plain-text folder is gone: the zip is all that is left.
        let left = tree(folder.url)
        #expect(!left.contains { $0.hasSuffix(".md") })
        #expect(left.count == 2 && left.last?.hasSuffix("/OpenJournal-export-2027-03-01.zip") == true)
    }

    @Test func finishedDeletesZip() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let model = ExportModel(directory: folder.url)
        await model.prepare(entries: entries, immichURL: nil)
        guard case .ready(let zip) = model.state else {
            Issue.record("not ready: \(model.state)")
            return
        }
        #expect(exists(zip))
        model.finished()
        #expect(!exists(zip))
        #expect(tree(folder.url).isEmpty)
        #expect(model.state == .idle)
    }

    @Test func failedExportLeavesNothing() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let model = ExportModel(directory: folder.url, pause: { throw CocoaError(.fileWriteOutOfSpace) })
        await model.prepare(entries: entries, immichURL: nil)
        #expect(model.state == .failed)
        #expect(tree(folder.url).isEmpty)
    }

    @Test func sweepDeletesLeftovers() throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let first = try leftover(in: folder.url)
        let second = try leftover(in: folder.url)
        try Data("other".utf8).write(to: folder.url.appendingPathComponent("keep.txt"))
        try FileManager.default.createDirectory(
            at: folder.url.appendingPathComponent("oj-uitest-store"), withIntermediateDirectories: true)
        ExportModel.sweep(in: folder.url)
        #expect(!exists(first) && !exists(second))
        #expect(folder.files == ["keep.txt", "oj-uitest-store"])
    }

    @Test func lockDeletesExport() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        let model = try appModel(folder, marker: marker)
        await model.unlock()
        let export = model.makeExportModel()
        await export.prepare(entries: entries, immichURL: nil)
        guard case .ready(let zip) = export.state else {
            Issue.record("not ready: \(export.state)")
            return
        }
        // An export that ended without its share sheet (an earlier Settings) left its folder.
        let stray = try leftover(in: model.exportDirectory)
        #expect(exists(zip) && exists(stray))

        model.lockNow()
        #expect(!exists(zip))
        #expect(!exists(zip.deletingLastPathComponent()))
        #expect(!exists(stray))
        #expect(tree(model.exportDirectory).isEmpty)
        // The model a view may still hold offers no share sheet for the deleted zip.
        #expect(export.state == .idle)
    }

    @Test func lockStopsRunningExport() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        let gate = Gate()
        let cancelled = Flag(false)
        let model = try appModel(
            folder, marker: marker,
            exportPause: {
                await gate.hold()
                cancelled.value = Task.isCancelled
            })
        await model.unlock()
        let export = model.makeExportModel()
        let run = Task { await export.prepare(entries: entries, immichURL: nil) }
        // The plain files are written and the export waits before the zip.
        await gate.waitUntilHeld()
        #expect(export.state == .preparing)
        #expect(tree(model.exportDirectory).contains { $0.hasSuffix(".md") })

        model.lockNow()
        // Nothing is left at once, while the export still waits before its zip.
        #expect(tree(model.exportDirectory).isEmpty)
        await gate.release()
        await run.value
        // Stopped, not failed, and nothing is left: no plain file, no zip, no folder.
        #expect(cancelled.value)
        #expect(export.state == .idle)
        #expect(tree(model.exportDirectory).isEmpty)
    }

    @Test func launchDeletesExport() throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        let exports = folder.url.appendingPathComponent("exports", isDirectory: true)
        let stray = try leftover(in: exports)
        let model = try appModel(folder, marker: marker)
        #expect(model.exportDirectory == exports)
        #expect(!exists(stray))
    }

    @Test func launchSweepsSystemZip() throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let files = FileManager.default
        // The system's temporary zip of an export the app was stopped in, and a file that is not the export's.
        let leftover = folder.url.appendingPathComponent("CoordinatedZipFileX", isDirectory: true)
        try files.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data("zip".utf8).write(to: leftover.appendingPathComponent("a.zip"))
        try Data("other".utf8).write(to: folder.url.appendingPathComponent("unrelated.txt"))

        ExportModel.sweepSystemZips(in: folder.url)
        #expect(tree(folder.url) == ["unrelated.txt"])
    }

    @Test func makeExportModelKeepsTheOneInUse() async throws {
        let folder = TemporaryFolder()
        defer { folder.cleanUp() }
        let marker = HabitMarker.temporary()
        defer { marker.cleanUp() }
        let model = try appModel(folder, marker: marker)
        // Settings is made again while it shows: it gets the export it holds, the one the lock stops.
        let shown = model.makeExportModel()
        #expect(model.makeExportModel() === shown)
    }
}

/// Holds the export before its zip until the test releases it.
private actor Gate {
    private var held = false
    private var released = false
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func hold() async {
        held = true
        heldWaiters.forEach { $0.resume() }
        heldWaiters = []
        guard !released else { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilHeld() async {
        guard !held else { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
