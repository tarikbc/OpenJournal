import AppleJournalExport
import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore
import Testing

/// A temp copy (folder 700 under `RealInputs.tempRoot()`, files 600) of the real out folder's
/// `matches.json`, `decisions.json` and `run.json` (`OJ_REAL_OUT`), for a runner that writes its
/// report and state there. The real out folder is never written. Every failure records a fixed
/// message.
struct RealOutCopy {
    let folder: URL

    static func make() -> RealOutCopy? {
        guard let outPath = ProcessInfo.processInfo.environment["OJ_REAL_OUT"] else { return nil }
        let fm = FileManager.default
        guard let root = RealInputs.tempRoot() else { return nil }
        let folder = root.appendingPathComponent(
            "oj-real-out-\(UUID().uuidString.lowercased())", isDirectory: true)
        guard
            (try? fm.createDirectory(
                at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])) != nil
        else {
            Issue.record("REAL temp out folder cannot be made")
            return nil
        }
        let copy = RealOutCopy(folder: folder)
        let source = URL(fileURLWithPath: outPath, isDirectory: true)
        let matches = MatchStore.file(out: source)
        for from in [matches, DecisionStore.file(out: source), source.appendingPathComponent("run.json")] {
            guard fm.fileExists(atPath: from.path) else {
                guard from != matches else {
                    Issue.record("REAL out folder has no matches.json")
                    copy.remove()
                    return nil
                }
                continue
            }
            let to = folder.appendingPathComponent(from.lastPathComponent)
            guard (try? fm.copyItem(at: from, to: to)) != nil,
                (try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: to.path)) != nil
            else {
                Issue.record("REAL an out folder file cannot be copied")
                copy.remove()
                return nil
            }
        }
        return copy
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    /// The report's counts on one line: the plan counts, the outcomes and reasons that are not 0,
    /// and the content counts.
    static func countsLine(_ report: ImportReport) -> String {
        func n(_ key: String) -> Int { report.counts[key] ?? 0 }
        let outcomes = EntryOutcome.allCases.filter { n($0.rawValue) > 0 }.map { "\($0.rawValue)=\(n($0.rawValue))" }
        let reasons = ReportReason.allCases.filter { n($0.rawValue) > 0 }.map { "\($0.rawValue)=\(n($0.rawValue))" }
        typealias Key = ImportReport.CountKey
        return "entries=\(n(Key.entries)) problems=\(report.problems.count) warnings=\(report.warnings.count) "
            + "searchPicksUnchecked=\(n(Key.searchPicksUnchecked)) | " + outcomes.joined(separator: " ")
            + " | linked=\(n(Key.linked)) places=\(n(Key.places)) extras=\(n(Key.extras)) "
            + "attachments=\(n(Key.attachments)) | items: " + reasons.joined(separator: " ")
    }
}

/// The import of the real export, without a server. Runs only with OJ_REAL_EXPORT and OJ_REAL_OUT
/// set, on a temp copy of the out folder's files; it makes no network call (no OpenJournal
/// client, no Immich client, so the search pick counts as unchecked) and prints counts only.
@Suite struct RealImportTests {
    @Test(.enabled(if: RealInputs.isEnabled)) func realExportDryRun() async {
        guard let exportPath = ProcessInfo.processInfo.environment["OJ_REAL_EXPORT"] else { return }
        guard let out = RealOutCopy.make() else { return }
        defer { out.remove() }
        guard let export = try? ExportParser.parse(folder: URL(fileURLWithPath: exportPath)) else {
            Issue.record("REAL export folder has no Entries folder")
            return
        }
        let log = ImportE2E.Log()
        let dependencies = ImportDependencies(
            secrets: MemorySecretStore(),
            connect: { _, _ in
                log.otherServer()
                return FakeImportServer()
            },
            immich: { _, _ in
                log.immichClient()
                return ImmichClient(
                    baseURL: URL(string: "https://immich.invalid")!, apiKey: "none", session: ImportE2E.session)
            },
            readSecret: { prompt in
                log.prompt(prompt)
                throw ImportE2E.Failed(description: "no prompt in a dry run")
            },
            say: { log.say($0) })
        let report: ImportReport
        do {
            let options = try ImportOptions.parse(
                ["import", "--out", out.folder.path, "--export", exportPath, "--allow-undecided"], environment: [:])
            report = try await ImportRunner(options: options, dependencies: dependencies).run()
        } catch {
            Issue.record(Comment(rawValue: "REAL dry run stopped: " + ImportMessages.message(for: error)))
            return
        }
        print("REAL dry run: " + RealOutCopy.countsLine(report))

        let isDryRun = report.mode == .dryRun
        let problems = report.problems.count
        let tooLarge = report.count(.tooLarge)
        let written = report.count(.created) + report.count(.updated) + report.count(.unchanged)
        let exportCount = export.entries.count
        let calls = log.otherServers + log.immichClients + log.prompts.count
        let saved = FileManager.default.fileExists(atPath: ImportReport.file(out: out.folder).path)
        #expect(isDryRun)
        #expect(problems == 0)
        #expect(tooLarge == 0)
        #expect(written == exportCount)
        #expect(calls == 0)
        #expect(saved)
    }
}
