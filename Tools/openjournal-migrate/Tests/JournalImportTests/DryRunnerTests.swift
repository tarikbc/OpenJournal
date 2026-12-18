import AppleJournalExport
import Foundation
import JournalImport
import OpenJournalCore
import Testing

private let e1 = ImportFixtures.entry1
private let e2 = ImportFixtures.entry2
private let e3 = ImportFixtures.entry3

/// A builder like the dry run's: ids from a throwaway key (never the journal key).
private func throwawayBuilder(_ rig: ImportRig) -> EntryBuilder {
    EntryBuilder(
        exportRoot: rig.builder.exportRoot, timeZone: rig.builder.timeZone, ids: ImportIDs(key: JournalKey.generate()))
}

@Suite struct DryRunnerTests {
    @Test func dryRunMakesNoServerCalls() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let uploader = FakeUploader()
        let before = try FileManager.default.contentsOfDirectory(atPath: rig.out.path).sorted()

        let report = try DryRunner.run(
            rig.plan, builder: throwawayBuilder(rig), state: nil, uploadUnmatched: true, server: rig.server,
            uploader: uploader)
        #expect(report.mode == .dryRun)
        #expect(report.entries.allSatisfy { $0.outcome == .created })
        #expect(await rig.server.calls.isEmpty)
        #expect(await uploader.calls.isEmpty)
        #expect(await uploader.checks.isEmpty)
        // It writes nothing: no state file, no report (the caller saves the report).
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.out.path).sorted() == before)
        #expect(try ImportState.load(out: rig.out) == nil)
    }

    @Test func dryRunPredictsTheCommit() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let dry = try DryRunner.run(rig.plan, builder: throwawayBuilder(rig), state: nil, uploadUnmatched: false)
        let commit = try await rig.commit()
        #expect(dry.entries == commit.entries)
        #expect(dry.items == commit.items)
        #expect(dry.counts == commit.counts)
    }

    @Test func dryRunComparesWithState() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit()
        let state = try #require(try rig.savedState())
        let builder = throwawayBuilder(rig)

        let same = try DryRunner.run(rig.plan, builder: builder, state: state, uploadUnmatched: false)
        #expect(same.entries.allSatisfy { $0.outcome == .unchanged })

        let decided = rig.plan(e2) { $0.replacing("P3", action: .link(immichAssetId: "im-p3", type: .photo)) }
        let changed = try DryRunner.run(decided, builder: builder, state: state, uploadUnmatched: false)
        #expect(outcomes(changed) == [e1: .unchanged, e2: .updated, e3: .unchanged])

        var partial = state
        partial.entries[e3] = nil
        let missing = try DryRunner.run(rig.plan, builder: builder, state: partial, uploadUnmatched: false)
        #expect(outcomes(missing) == [e1: .unchanged, e2: .unchanged, e3: .created])
        #expect(try ImportState.load(out: rig.out) == state)
    }

    @Test func dryRunFlagsOversizeBlob() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit()
        let state = try #require(try rig.savedState())
        try rig.makeLarge(e3)

        let report = try DryRunner.run(rig.plan, builder: throwawayBuilder(rig), state: state, uploadUnmatched: false)
        #expect(outcomes(report) == [e1: .unchanged, e2: .unchanged, e3: .tooLarge])
        #expect(report.count(.tooLarge) == 1)
        #expect(report.summary.contains("  tooLarge: 1 (not sent)"))

        // Just under the limit: not flagged.
        try rig.makeLarge(e3, bytes: 900_000)
        let fits = try DryRunner.run(rig.plan, builder: throwawayBuilder(rig), state: nil, uploadUnmatched: false)
        #expect(outcomes(fits)[e3] == .created)
    }

    @Test func dryRunCountsUploadsOnlyWhenAsked() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let builder = throwawayBuilder(rig)

        let without = try DryRunner.run(rig.plan, builder: builder, state: nil, uploadUnmatched: false)
        #expect(without.count(.uploaded) == 0)
        #expect(without.count(.notInImmich) == 1)
        #expect(without.counts["linked"] == 4)

        let with = try DryRunner.run(rig.plan, builder: builder, state: nil, uploadUnmatched: true)
        #expect(with.count(.uploaded) == 1)
        #expect(with.count(.notInImmich) == 0)
        #expect(with.counts["linked"] == 5)
        #expect(with.items.contains(ReportItem(entryFile: e2, assetId: "P4", kind: "photo", reason: .uploaded)))
    }

    @Test func dryRunGivesEachUploadItsOwnPlaceholder() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        let plan = rig.plan(e2) { $0.replacing("P3", action: .upload(type: .photo)) }
            .replacingEntry(e1) { $0.replacing("P1", action: .upload(type: .photo)) }

        let report = try DryRunner.run(plan, builder: throwawayBuilder(rig), state: nil, uploadUnmatched: true)
        #expect(report.count(.uploaded) == 3)
        #expect(report.count(.duplicateLink) == 0)
        #expect(report.counts["linked"] == 6)
    }

    @Test func dryRunUsesRecordedUploads() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        _ = try await rig.commit(uploader: FakeUploader())
        let state = try #require(try rig.savedState())
        #expect(state.immichUploads.count == 1)

        for uploadUnmatched in [false, true] {
            let report = try DryRunner.run(
                rig.plan, builder: throwawayBuilder(rig), state: state, uploadUnmatched: uploadUnmatched)
            #expect(report.entries.allSatisfy { $0.outcome == .unchanged })
            #expect(report.count(.uploaded) == 1)
            #expect(report.count(.notInImmich) == 0)
        }
    }

    @Test func dryRunOfRefusedPlanHasNoItems() async throws {
        let rig = try await ImportRig.make()
        defer { rig.f.remove() }
        var plan = rig.plan
        plan.problems = [
            PlanProblem(kind: .undecided, entryFile: e2, assetId: "P3"),
            PlanProblem(kind: .undecided, entryFile: e2, assetId: "P4"),
            PlanProblem(kind: .matchesRetry),
        ]
        plan.warnings = [PlanProblem(kind: .dayDecisionWrongFrom, entryFile: e3)]

        let report = try DryRunner.run(plan, builder: throwawayBuilder(rig), state: nil, uploadUnmatched: false)
        #expect(report == ImportReport.refused(plan, mode: .dryRun))
        #expect(report.problems == plan.problems)
        #expect(report.warnings == plan.warnings)
        #expect(report.entries.isEmpty)
        #expect(report.items.isEmpty)
        #expect(report.counts["problems"] == 3)
        #expect(report.count(.created) == 0)
        #expect(
            report.summary == [
                "The import cannot run: 3 problem(s).",
                "  undecided: 2",
                "  matchesRetry: 1",
                "Warnings: 1",
                "  dayDecisionWrongFrom: 1",
                "Details: import-report.json in the out folder.",
            ])
    }
}

extension ImportPlan {
    /// The plan with `change` applied to the entry `file`.
    func replacingEntry(_ file: String, _ change: (ResolvedEntry) -> ResolvedEntry) -> ImportPlan {
        var plan = self
        plan.entries = entries.map { $0.entry.sourceFile == file ? change($0) : $0 }
        return plan
    }
}
