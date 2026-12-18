import AppleJournalExport
import CryptoKit
import Foundation
import JournalImport
import MediaMatcher
import Testing

/// The plan of the real export. Runs only with OJ_REAL_EXPORT and OJ_REAL_OUT set. It reads temp
/// copies of the out folder's `matches.json` and `decisions.json` (the out folder is never written),
/// makes no network call (no Immich lookup, so search picks count as unchecked), and prints counts
/// and fixed messages only: no `try`, `#require` or `#expect` may fail with a value that holds a
/// path, a file name, an Immich id or text.
@Suite struct RealPlanTests {
    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["OJ_REAL_EXPORT"] != nil
                && ProcessInfo.processInfo.environment["OJ_REAL_OUT"] != nil))
    func realPlanCounts() async {
        let env = ProcessInfo.processInfo.environment
        guard let exportPath = env["OJ_REAL_EXPORT"], let outPath = env["OJ_REAL_OUT"] else { return }
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(
            "oj-real-plan-\(UUID().uuidString.lowercased())", isDirectory: true)
        guard
            (try? fm.createDirectory(
                at: temp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
        else {
            Issue.record("REAL temp folder cannot be made")
            return
        }
        defer { try? fm.removeItem(at: temp) }

        let out = URL(fileURLWithPath: outPath, isDirectory: true)
        let matchesCopy = temp.appendingPathComponent("matches.json")
        let decisionsCopy = temp.appendingPathComponent("decisions.json")
        guard (try? fm.copyItem(at: MatchStore.file(out: out), to: matchesCopy)) != nil else {
            Issue.record("REAL out folder has no readable matches.json")
            return
        }
        let hasDecisions = fm.fileExists(atPath: DecisionStore.file(out: out).path)
        if hasDecisions, (try? fm.copyItem(at: DecisionStore.file(out: out), to: decisionsCopy)) == nil {
            Issue.record("REAL decisions.json cannot be copied")
            return
        }
        guard let data = try? Data(contentsOf: matchesCopy),
            let matches = try? JSONDecoder().decode(MatchFile.self, from: data)
        else {
            Issue.record("REAL matches.json does not decode")
            return
        }
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        var decisions: DecisionsFile?
        if hasDecisions {
            guard let copy = try? Data(contentsOf: decisionsCopy),
                let decoded = try? JSONDecoder().decode(DecisionsFile.self, from: copy)
            else {
                Issue.record("REAL decisions.json does not decode")
                return
            }
            decisions = decoded
        }
        guard let export = try? ExportParser.parse(folder: URL(fileURLWithPath: exportPath)) else {
            Issue.record("REAL export folder has no Entries folder")
            return
        }
        guard
            let strict = try? await ImportPlanner.plan(
                export: export, matches: matches, matchesSHA: sha, decisions: decisions, allowUndecided: false,
                lookup: nil, requireLookup: false),
            let loose = try? await ImportPlanner.plan(
                export: export, matches: matches, matchesSHA: sha, decisions: decisions, allowUndecided: true,
                lookup: nil, requireLookup: false)
        else {
            Issue.record("REAL plan threw")
            return
        }

        func byKind(_ problems: [PlanProblem]) -> String {
            let text = Dictionary(grouping: problems, by: \.kind.rawValue)
                .map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: " ")
            return text.isEmpty ? "none" : text
        }
        func label(_ action: AssetAction) -> String {
            switch action {
            case .link(_, let type): return "link.\(type.rawValue)"
            case .upload(let type): return "upload.\(type.rawValue)"
            case .attachment: return "attachment"
            case .content: return "content"
            case .omit: return "omit"
            case .undecided: return "undecided"
            case .notImported(let reason): return "notImported.\(reason.rawValue)"
            }
        }
        var actions: [String: Int] = [:]
        for entry in loose.entries {
            for asset in entry.assets { actions[label(asset.action), default: 0] += 1 }
        }
        let utc = DateFormatter()
        utc.locale = Locale(identifier: "en_US_POSIX")
        utc.timeZone = TimeZone(identifier: "UTC")
        utc.dateFormat = "yyyy-MM-dd"
        var moved = 0
        var movedFar = 0
        for entry in loose.entries where entry.day != entry.entry.day {
            moved += 1
            if let a = utc.date(from: entry.day), let b = utc.date(from: entry.entry.day),
                abs(a.timeIntervalSince(b)) > 86_400 + 1
            {
                movedFar += 1
            }
        }
        let assetCount = loose.entries.reduce(0) { $0 + $1.assets.count }
        print("REAL plan entries=\(loose.entries.count) assets=\(assetCount) decisionsFile=\(hasDecisions)")
        print("REAL plan decisions for these matches=\(decisions.map { $0.matches == sha } ?? false)")
        print("REAL plan problems without --allow-undecided: \(byKind(strict.problems))")
        print("REAL plan problems with --allow-undecided: \(byKind(loose.problems))")
        print("REAL plan warnings: \(byKind(loose.warnings))")
        print("REAL plan actions: \(actions.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " "))")
        print(
            "REAL plan undecided=\(loose.undecided.count) searchPicksUnchecked=\(loose.searchPicksUnchecked) "
                + "daysMoved=\(moved) movedMoreThanOneDay=\(movedFar)")

        #expect(loose.entries.count == export.entries.count)
        #expect(assetCount == export.entries.reduce(0) { $0 + $1.assets.count })
        #expect(loose.problems.count == 0)
        #expect(strict.problems.count == strict.undecided.count)
    }
}
