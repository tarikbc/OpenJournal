import AppleJournalExport
import CryptoKit
import Foundation
import MediaMatcher
import Testing

/// The real export and temp copies of the real out folder's `matches.json` and `decisions.json`,
/// for the env-gated tests (`OJ_REAL_EXPORT`, `OJ_REAL_OUT`). The out folder is never written.
/// Every failure records a fixed message: a thrown error could hold a path or a file name.
struct RealInputs {
    var export: ExportParseResult
    var matches: MatchFile
    /// The SHA-256 (hex) of `matches.json`.
    var matchesSHA: String
    var decisions: DecisionsFile?
    var hasDecisionsFile: Bool

    static var isEnabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["OJ_REAL_EXPORT"] != nil && env["OJ_REAL_OUT"] != nil
    }

    static let noTempRoot = "REAL TMPDIR must be set to an existing private folder for the temp copies"

    /// The parent folder of every temp folder that holds real data: `TMPDIR`, which must be an
    /// existing folder. There is no fallback to the user's temp folder: `scripts/e2e.sh import`
    /// sets `TMPDIR` to a folder its exit trap removes, so a killed test leaves no copy behind.
    /// (On macOS, `FileManager.temporaryDirectory` ignores `TMPDIR`.)
    static func tempRoot(environment: [String: String]) -> URL? {
        guard let path = environment["TMPDIR"], !path.isEmpty else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else {
            return nil
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// `tempRoot(environment:)` of this process; nil with a recorded issue (a fixed message).
    static func tempRoot() -> URL? {
        guard let root = tempRoot(environment: ProcessInfo.processInfo.environment) else {
            Issue.record(Comment(rawValue: noTempRoot))
            return nil
        }
        return root
    }

    /// Nil (with a recorded issue when the variables are set) when an input cannot be read.
    static func load() -> RealInputs? {
        let env = ProcessInfo.processInfo.environment
        guard let exportPath = env["OJ_REAL_EXPORT"], let outPath = env["OJ_REAL_OUT"] else { return nil }
        let fm = FileManager.default
        guard let root = tempRoot() else { return nil }
        let temp = root.appendingPathComponent(
            "oj-real-inputs-\(UUID().uuidString.lowercased())", isDirectory: true)
        guard
            (try? fm.createDirectory(
                at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])) != nil
        else {
            Issue.record("REAL temp folder cannot be made")
            return nil
        }
        defer { try? fm.removeItem(at: temp) }

        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        let matchesCopy = temp.appendingPathComponent("matches.json")
        let decisionsCopy = temp.appendingPathComponent("decisions.json")
        guard (try? fm.copyItem(at: MatchStore.file(out: out), to: matchesCopy)) != nil else {
            Issue.record("REAL out folder has no readable matches.json")
            return nil
        }
        let hasDecisions = fm.fileExists(atPath: DecisionStore.file(out: out).path)
        if hasDecisions, (try? fm.copyItem(at: DecisionStore.file(out: out), to: decisionsCopy)) == nil {
            Issue.record("REAL decisions.json cannot be copied")
            return nil
        }
        guard let data = try? Data(contentsOf: matchesCopy),
            let matches = try? JSONDecoder().decode(MatchFile.self, from: data)
        else {
            Issue.record("REAL matches.json does not decode")
            return nil
        }
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var decisions: DecisionsFile?
        if hasDecisions {
            guard let copy = try? Data(contentsOf: decisionsCopy),
                let decoded = try? JSONDecoder().decode(DecisionsFile.self, from: copy)
            else {
                Issue.record("REAL decisions.json does not decode")
                return nil
            }
            decisions = decoded
        }
        guard let export = try? ExportParser.parse(folder: URL(fileURLWithPath: exportPath)) else {
            Issue.record("REAL export folder has no Entries folder")
            return nil
        }
        return RealInputs(
            export: export, matches: matches, matchesSHA: sha, decisions: decisions, hasDecisionsFile: hasDecisions)
    }
}
