import AppleJournalExport
import Foundation
import JournalImport
import OpenJournalCore
import Testing

/// Builds every entry of the real export's plan. Runs only with OJ_REAL_EXPORT and OJ_REAL_OUT set.
/// It reads temp copies of the out folder's files (see `RealInputs`), uses two throwaway journal
/// keys, makes no network call and prints counts only: no `try`, `#require` or `#expect` may fail
/// with a value that holds a path, a file name, an Immich id or text.
@Suite struct RealBuildTests {
    @Test(.enabled(if: RealInputs.isEnabled))
    func realBuildCounts() async {
        guard let inputs = RealInputs.load() else { return }
        guard
            let plan = try? await ImportPlanner.plan(
                export: inputs.export, matches: inputs.matches, matchesSHA: inputs.matchesSHA,
                decisions: inputs.decisions, allowUndecided: true, lookup: nil, requireLookup: false)
        else {
            Issue.record("REAL plan threw")
            return
        }
        let zone = TimeZone(identifier: "America/Sao_Paulo")!
        let key = JournalKey.generate()
        let builder = EntryBuilder(exportRoot: inputs.export.root, timeZone: zone, ids: ImportIDs(key: key))
        let other = EntryBuilder(
            exportRoot: inputs.export.root, timeZone: zone, ids: ImportIDs(key: JournalKey.generate()))

        var failures: [String: Int] = [:]
        var built: [BuiltEntry] = []
        var sameHash = 0
        var hashFailures = 0
        var fallbackTimes = 0
        var sealFailures = 0
        var tooLarge = 0
        var largestBlob = 0
        var usableVisits = 0
        var nonASCIINames = 0
        var notNFCNames = 0
        var sameUnderOtherForm = 0
        var nfcSources = 0
        for resolved in plan.entries {
            let result: BuiltEntry
            do {
                result = try builder.build(resolved, uploaded: [:])
            } catch let error as EntryBuildError {
                failures["\(error)", default: 0] += 1
                continue
            } catch {
                failures["other", default: 0] += 1
                continue
            }
            built.append(result)
            // Unicode forms: the id and the source of the NFC and the NFD spelling must be the same.
            let name = resolved.entry.sourceFile
            let nfc = name.precomposedStringWithCanonicalMapping
            let nfd = name.decomposedStringWithCanonicalMapping
            if !name.utf8.allSatisfy({ $0 < 0x80 }) { nonASCIINames += 1 }
            if !name.utf8.elementsEqual(nfc.utf8) { notNFCNames += 1 }
            if builder.ids.entryID(sourceFile: nfc) == result.entry.id,
                builder.ids.entryID(sourceFile: nfd) == result.entry.id
            {
                sameUnderOtherForm += 1
            }
            if let source = result.entry.source, source.utf8.elementsEqual(("apple-journal:" + nfc).utf8) {
                nfcSources += 1
            }
            if let again = try? other.build(resolved, uploaded: [:]),
                let a = try? ImportHash.of(result.entry), let b = try? ImportHash.of(again.entry)
            {
                if a == b { sameHash += 1 }
            } else {
                hashFailures += 1
            }
            let carried = resolved.assets.filter {
                switch $0.action {
                case .link, .upload, .attachment, .undecided: return $0.asset.sidecar?.date != nil
                default: return false
                }
            }
            if carried.isEmpty { fallbackTimes += 1 }
            for asset in resolved.assets where asset.action == .content {
                usableVisits +=
                    (asset.asset.sidecar?.visits ?? []).filter {
                        $0.latitude.isFinite && $0.longitude.isFinite && abs($0.latitude) <= 90
                            && abs($0.longitude) <= 180
                    }.count
            }
            if let blob = try? EntryCipher.seal(.entry(result.entry), id: result.entry.id, revision: 1, key: key) {
                largestBlob = max(largestBlob, blob.count)
                if blob.count > OpenJournalLimits.maxEntryBlobBytes { tooLarge += 1 }
            } else {
                sealFailures += 1
            }
        }

        func counted(_ pairs: [(String, Int)]) -> String {
            let text = Dictionary(pairs, uniquingKeysWith: +).map { "\($0.key)=\($0.value)" }.sorted()
                .joined(separator: " ")
            return text.isEmpty ? "none" : text
        }
        let entries = built.map(\.entry)
        let media = entries.flatMap(\.media)
        let extras = entries.flatMap(\.extras)
        let items = built.flatMap(\.items)
        let ids = Set(entries.map(\.id))
        let attachmentIds = Set(entries.flatMap(\.attachments).map(\.id))
        let failed = counted(failures.map { ($0.key, $0.value) })
        let places = entries.flatMap(\.places).count
        let withPlaces = entries.filter { !$0.places.isEmpty }.count
        let reasons = counted(items.map { ("\($0.reason.rawValue).\($0.kind ?? "-")", 1) })
        let titled = entries.filter { $0.title != nil }.count
        let emptyBodies = entries.filter { $0.body.isEmpty }.count
        print("REAL build entries=\(plan.entries.count) built=\(built.count) failures=\(failed)")
        print("REAL build media=\(media.count) \(counted(media.map { ($0.type.rawValue, 1) }))")
        print("REAL build places=\(places) usableVisits=\(usableVisits) entriesWithPlaces=\(withPlaces)")
        print("REAL build extras=\(extras.count) \(counted(extras.map { ($0.kind, 1) }))")
        print("REAL build attachments=\(attachmentIds.count)")
        print("REAL build items=\(items.count) \(reasons)")
        print("REAL build titles=\(titled) emptyBodies=\(emptyBodies) createdAtFallback=\(fallbackTimes)")
        print("REAL build uniqueEntryIds=\(ids.count) sameHashUnderOtherKey=\(sameHash) hashFailures=\(hashFailures)")
        print("REAL build names nonASCII=\(nonASCIINames) notNFC=\(notNFCNames) nfcSources=\(nfcSources)")
        print("REAL build sameIdForNFCAndNFD=\(sameUnderOtherForm)")
        print("REAL build sealFailures=\(sealFailures) blobsOverLimit=\(tooLarge) largestBlobKiB=\(largestBlob / 1024)")

        #expect(built.count == plan.entries.count)
        #expect(ids.count == built.count)
        #expect(sameHash == built.count)
        #expect(sameUnderOtherForm == built.count)
        #expect(nfcSources == built.count)
        #expect(sealFailures == 0)
    }
}

/// The dry run over the real export's plan. Runs only with OJ_REAL_EXPORT and OJ_REAL_OUT set: temp
/// copies of the out folder's files, a throwaway key, no state, no server or Immich call, nothing
/// written. Prints the report's summary lines only (counts and fixed text).
@Suite struct RealDryRunTests {
    @Test(.enabled(if: RealInputs.isEnabled))
    func realDryRunCounts() async {
        guard let inputs = RealInputs.load() else { return }
        guard
            let plan = try? await ImportPlanner.plan(
                export: inputs.export, matches: inputs.matches, matchesSHA: inputs.matchesSHA,
                decisions: inputs.decisions, allowUndecided: true, lookup: nil, requireLookup: false)
        else {
            Issue.record("REAL plan threw")
            return
        }
        let builder = EntryBuilder(
            exportRoot: inputs.export.root, timeZone: TimeZone(identifier: "America/Sao_Paulo")!,
            ids: ImportIDs(key: JournalKey.generate()))
        for uploadUnmatched in [false, true] {
            guard let report = try? DryRunner.run(plan, builder: builder, state: nil, uploadUnmatched: uploadUnmatched)
            else {
                Issue.record("REAL dry run threw")
                return
            }
            print("REAL dry run uploadUnmatched=\(uploadUnmatched)")
            for line in report.summary { print("REAL dry run | \(line)") }
            #expect(report.problems.isEmpty)
            #expect(report.count(.tooLarge) == 0)
            #expect(report.count(.created) == plan.entries.count)
            #expect(report.entries.count == plan.entries.count)
        }
    }
}
