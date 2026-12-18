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

    /// The parent folder of every temp folder that holds real data: `TMPDIR` when it is set, else
    /// the user's temp folder. (On macOS, `FileManager.temporaryDirectory` ignores `TMPDIR`, so a
    /// caller could not choose where the copies go.)
    static var tempRoot: URL {
        if let path = ProcessInfo.processInfo.environment["TMPDIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
    }

    /// Nil (with a recorded issue when the variables are set) when an input cannot be read.
    static func load() -> RealInputs? {
        let env = ProcessInfo.processInfo.environment
        guard let exportPath = env["OJ_REAL_EXPORT"], let outPath = env["OJ_REAL_OUT"] else { return nil }
        let fm = FileManager.default
        let temp = tempRoot.appendingPathComponent(
            "oj-real-inputs-\(UUID().uuidString.lowercased())", isDirectory: true)
        guard
            (try? fm.createDirectory(
                at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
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
