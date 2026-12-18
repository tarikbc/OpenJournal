import AppleJournalExport
import Foundation
import JournalImport
import MediaMatcher
import OpenJournalCore
import Testing

private let e1 = ImportFixtures.entry1
private let e2 = ImportFixtures.entry2
private let e3 = ImportFixtures.entry3

private struct ProbeNotExpected: Error {}

/// The planner over the fixture, with its own decisions unless others are given.
private func plan(
    _ f: ImportFixture, export: ExportParseResult? = nil, matches: MatchFile? = nil, sha: String? = nil,
    decisions: DecisionsFile?, allowUndecided: Bool = true, lookup: (any AssetLookup)? = nil,
    requireLookup: Bool = false,
    probe: (URL) async throws -> MediaInfo = { _ in throw ProbeNotExpected() }
) async throws -> ImportPlan {
    try await ImportPlanner.plan(
        export: export ?? f.export, matches: matches ?? f.matches, matchesSHA: sha ?? f.matchesSHA,
        decisions: decisions, allowUndecided: allowUndecided, lookup: lookup, requireLookup: requireLookup,
        probe: probe)
}

/// The fixture's decisions with more media choices after its own, and the given day choices
/// (nil keeps the fixture's).
private func decided(_ f: ImportFixture, _ media: [MediaDecision], days: [DayDecision]? = nil) -> DecisionsFile {
    DecisionsFile(matches: f.matchesSHA, media: f.decisions.media + media, days: days ?? f.decisions.days)
}

private func review(_ entry: String, _ id: String, _ immich: String?, picked: String? = nil) -> MediaDecision {
    MediaDecision(kind: .review, entryFile: entry, assetId: id, immichAssetId: immich, picked: picked)
}

private func override(_ entry: String, _ id: String, _ immich: String?) -> MediaDecision {
    MediaDecision(kind: .override, entryFile: entry, assetId: id, immichAssetId: immich)
}

private func omit(_ entry: String, _ id: String) -> MediaDecision {
    MediaDecision(kind: .omit, entryFile: entry, assetId: id, immichAssetId: nil)
}

private func problem(_ kind: PlanProblem.Kind, _ entry: String? = nil, _ id: String? = nil) -> PlanProblem {
    PlanProblem(kind: kind, entryFile: entry, assetId: id)
}

extension ImportPlan {
    /// The action of the first asset with this id.
    func action(_ assetId: String) -> AssetAction? {
        entries.flatMap(\.assets).first { $0.asset.id == assetId }?.action
    }

    func entry(_ file: String) -> ResolvedEntry? {
        entries.first { $0.entry.sourceFile == file }
    }
}

@Suite struct ImportPlannerTests {
    // MARK: The fixture

    @Test func fixtureExportParsesClean() throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        #expect(f.export.issues.isEmpty)
        #expect(f.export.entries.map(\.sourceFile) == [e1, e2, e3])
        #expect(f.export.entries.map(\.day) == ["2026-03-02", "2026-03-03", "2026-03-05"])
        #expect(f.export.entries.map(\.title) == ["River walk", nil, "Notes"])
        #expect(f.export.entries.map { $0.assets.map(\.id) } == [
            ["P1", "L1", "V1", "M1", "W1"], ["P2", "P3", "P4", "A1", "MU1", "C1", "S1"], ["G1", "X1", "MA1"],
        ])
        #expect(f.export.entries.map { $0.assets.map(\.kind) } == [
            [.photo, .livePhoto, .video, .multiPinMap, .workoutRoute],
            [.photo, .photo, .photo, .audio, .music, .contact, .stateOfMind],
            [.genericMap, .unknown, .motionActivity],
        ])
        let assets = f.export.entries.flatMap(\.assets)
        func asset(_ id: String) -> ExportAsset? { assets.first { $0.id == id } }
        let iso = ISO8601DateFormatter()
        #expect(asset("P1")?.sidecar?.date == iso.date(from: "2026-03-02T18:00:00Z"))
        #expect(asset("L1")?.sidecar?.date == iso.date(from: "2026-03-02T17:30:00Z"))
        #expect(asset("V1")?.sidecar?.date == iso.date(from: "2026-03-02T18:10:00Z"))
        #expect(asset("V1")?.file == "Resources/V1.mov")
        #expect(asset("A1")?.file == "Resources/AUDIO-0001.m4a")
        #expect(asset("G1")?.sidecar == nil)
        #expect(asset("M1")?.sidecar?.visits == [
            Visit(latitude: 38.7, longitude: -9.14, city: "Lisbon", placeName: "Park"),
            Visit(latitude: 38.71, longitude: -9.15, city: "Lisbon"),
        ])
        let audio = try Data(contentsOf: f.exportFolder.appendingPathComponent("Resources/AUDIO-0001.m4a"))
        #expect(audio.count == 4096)
        let html = try Data(contentsOf: f.exportFolder.appendingPathComponent(e1))
        #expect(try BodyMarkdown.markdown(entryHTML: html) == ImportFixtures.entry1Body)
    }

    @Test func fixtureSidecarsHaveDetails() throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let assets = f.export.entries.flatMap(\.assets)
        func details(_ id: String) -> AssetDetails? {
            assets.first { $0.id == id }.flatMap { AssetDetails.read($0, root: f.export.root) }
        }
        #expect(details("W1")?.type == "Outdoor Walk")
        #expect(details("W1")?.distance == "2.1 km")
        #expect(details("W1")?.duration == 2040)
        #expect(details("MU1")?.song == "Song")
        #expect(details("MU1")?.artistName == "Artist")
        #expect(details("MU1")?.albumName == "Album")
        #expect(details("C1")?.name == "Ana")
        #expect(details("S1")?.labels == "Calm")
        #expect(details("S1")?.associations == "Work")
        #expect(details("MA1")?.localizedActivityName == "Walking")
        #expect(details("MA1")?.steps == "5,120")
    }

    @Test func fixtureOutFolderFiles() throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        #expect(try MatchStore.load(out: f.out) == f.matches)
        let decisions = try JSONDecoder().decode(
            DecisionsFile.self, from: Data(contentsOf: DecisionStore.file(out: f.out)))
        #expect(decisions == f.decisions)
        #expect(decisions.matches == f.matchesSHA)
        #expect(try MatchOptions.recordedServer(out: f.out) == ImportFixtures.immich)
        #expect(try MatchOptions.recordedExport(out: f.out)?.standardizedFileURL.path
            == f.exportFolder.standardizedFileURL.path)
    }

    /// Every action of the fixture plan, for the later tasks that build on it.
    @Test func fixturePlanActions() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(f, decisions: f.decisions)
        #expect(p.entries.map(\.entry.sourceFile) == [e1, e2, e3])
        #expect(p.entries.map(\.day) == ["2026-03-02", "2026-03-02", "2026-03-05"])
        #expect(p.entries.map { $0.assets.map(\.action) } == [
            [
                .link(immichAssetId: "im-p1", type: .photo), .link(immichAssetId: "im-l1", type: .livePhoto),
                .link(immichAssetId: "im-v1", type: .video), .content, .content,
            ],
            [
                .link(immichAssetId: "im-p2b", type: .photo), .undecided, .upload(type: .photo), .attachment,
                .content, .content, .content,
            ],
            [.content, .notImported(.unknownKind), .content],
        ])
        #expect(p.entries.map { $0.assets.map(\.asset) } == f.export.entries.map(\.assets))
        #expect(p.problems.isEmpty)
        #expect(p.warnings.isEmpty)
        #expect(p.undecided == [AssetRef(entryFile: e2, assetId: "P3")])
        #expect(p.searchPicksUnchecked == 0)
        #expect(p.isRunnable)
    }

    // MARK: Media choices

    @Test func matchedIsLinked() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(f, decisions: f.decisions)
        #expect(p.action("P1") == .link(immichAssetId: "im-p1", type: .photo))
        #expect(p.action("V1") == .link(immichAssetId: "im-v1", type: .video))
    }

    @Test func livePhotoLinksAsLivePhoto() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let linked = try await plan(f, decisions: f.decisions)
        #expect(linked.action("L1") == .link(immichAssetId: "im-l1", type: .livePhoto))
        // Only the still exists in the export: an upload is a photo.
        let p = try await plan(f, decisions: decided(f, [override(e1, "L1", nil)]))
        #expect(p.action("L1") == .upload(type: .photo))
    }

    @Test func reviewDecisionLinksChoice() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        #expect(try await plan(f, decisions: f.decisions).action("P2") == .link(immichAssetId: "im-p2b", type: .photo))
        let p = try await plan(f, decisions: decided(f, [review(e2, "P3", "im-p3")]))
        #expect(p.action("P3") == .link(immichAssetId: "im-p3", type: .photo))
        #expect(p.undecided.isEmpty)
    }

    @Test func reviewNotInImmichIsUpload() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(f, decisions: decided(f, [review(e2, "P2", nil)]))
        #expect(p.action("P2") == .upload(type: .photo))
        #expect(p.problems.isEmpty)
    }

    @Test func suggestedIsNotADecision() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let strict = try await plan(f, decisions: f.decisions, allowUndecided: false)
        #expect(strict.action("P3") == .undecided)
        #expect(strict.undecided == [AssetRef(entryFile: e2, assetId: "P3")])
        #expect(strict.problems == [problem(.undecided, e2, "P3")])
        #expect(!strict.isRunnable)

        let allowed = try await plan(f, decisions: f.decisions, allowUndecided: true)
        #expect(allowed.action("P3") == .undecided)
        #expect(allowed.undecided == [AssetRef(entryFile: e2, assetId: "P3")])
        #expect(allowed.problems.isEmpty)
        #expect(allowed.isRunnable)
    }

    @Test func overrideReplacesMatch() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(f, decisions: decided(f, [override(e1, "P1", "im-p1b")]))
        #expect(p.action("P1") == .link(immichAssetId: "im-p1b", type: .photo))
        // The match itself is a valid override too.
        let same = try await plan(f, decisions: decided(f, [override(e1, "V1", "im-v1")]))
        #expect(same.action("V1") == .link(immichAssetId: "im-v1", type: .video))
        #expect(p.problems.isEmpty && same.problems.isEmpty)
    }

    @Test func overrideToNoneIsUpload() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(f, decisions: decided(f, [override(e1, "P1", nil), override(e1, "V1", nil)]))
        #expect(p.action("P1") == .upload(type: .photo))
        #expect(p.action("V1") == .upload(type: .video))
        #expect(p.problems.isEmpty)
    }

    @Test func overrideOutsideCandidatesRefused() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(
            f, decisions: decided(f, [override(e1, "P1", "im-other"), review(e2, "P3", "im-other")]))
        #expect(p.problems == [
            problem(.decisionAssetNotCandidate, e1, "P1"), problem(.decisionAssetNotCandidate, e2, "P3"),
        ])
        #expect(p.action("P1") == .notImported(.undecided))
        #expect(p.action("P3") == .notImported(.undecided))
        #expect(!p.isRunnable)
    }

    @Test func omitDropsAnyStatus() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(
            f, decisions: decided(f, [omit(e1, "P1"), omit(e2, "P3"), omit(e2, "P4"), omit(e1, "M1"), omit(e2, "A1")]),
            allowUndecided: false)
        for id in ["P1", "P3", "P4", "M1", "A1"] { #expect(p.action(id) == .omit) }
        #expect(p.undecided.isEmpty)
        #expect(p.problems.isEmpty)
    }

    @Test func lastDecisionWins() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(
            f,
            decisions: decided(
                f, [review(e2, "P2", "im-p2a"), omit(e2, "P3"), review(e2, "P3", "im-p3"), override(e1, "P1", nil)],
                days: [
                    DayDecision(entryFile: e2, from: "2026-03-03", to: "2026-03-01"),
                    DayDecision(entryFile: e2, from: "2026-03-03", to: "2026-03-02"),
                ]))
        #expect(p.action("P2") == .link(immichAssetId: "im-p2a", type: .photo))
        #expect(p.action("P3") == .link(immichAssetId: "im-p3", type: .photo))
        #expect(p.action("P1") == .upload(type: .photo))
        #expect(p.entry(e2)?.day == "2026-03-02")
        #expect(p.problems.isEmpty)
    }

    @Test func decisionStatusMismatchRefused() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(
            f,
            decisions: decided(
                f, [
                    review(e1, "P1", "im-p1"), override(e2, "P3", "im-p3"), review(e2, "P4", nil),
                    override(e1, "M1", nil),
                ]))
        // In export order.
        #expect(p.problems == [
            problem(.decisionStatusMismatch, e1, "P1"), problem(.decisionStatusMismatch, e1, "M1"),
            problem(.decisionStatusMismatch, e2, "P3"), problem(.decisionStatusMismatch, e2, "P4"),
        ])
        #expect(p.action("P1") == .notImported(.undecided))
        #expect(p.action("M1") == .notImported(.undecided))
    }

    @Test func decisionWithoutResultRefused() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(
            f,
            decisions: decided(
                f, [review(e1, "NOPE", "im-x"), omit("Entries/2026-03-09_Gone.html", "G9"), omit(e1, "NOPE")]))
        #expect(p.problems == [
            problem(.decisionWithoutResult, e1, "NOPE"),
            problem(.decisionWithoutResult, "Entries/2026-03-09_Gone.html", "G9"),
        ])
    }

    // MARK: Picks from "Show more from Immich"

    @Test func searchPickCheckedInImmich() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let pick = decided(f, [review(e2, "P3", "im-s1", picked: MediaDecision.searchPick)])

        let found = FakeLookup([FakeLookup.asset(id: "im-s1")])
        let linked = try await plan(f, decisions: pick, lookup: found, requireLookup: true)
        #expect(linked.action("P3") == .link(immichAssetId: "im-s1", type: .photo))
        #expect(linked.problems.isEmpty)
        #expect(linked.searchPicksUnchecked == 0)
        #expect(await found.calls == ["im-s1"])

        let missing = try await plan(f, decisions: pick, lookup: FakeLookup())
        #expect(missing.problems == [problem(.searchPickNotFound, e2, "P3")])
        #expect(missing.action("P3") == .notImported(.undecided))

        let trashed = try await plan(
            f, decisions: pick, lookup: FakeLookup([FakeLookup.asset(id: "im-s1", trashed: true)]))
        #expect(trashed.problems == [problem(.searchPickNotFound, e2, "P3")])

        let video = try await plan(
            f, decisions: pick, lookup: FakeLookup([FakeLookup.asset(id: "im-s1", type: .video)]))
        #expect(video.problems == [problem(.searchPickWrongType, e2, "P3")])

        let unchecked = try await plan(f, decisions: pick, lookup: nil)
        #expect(unchecked.action("P3") == .link(immichAssetId: "im-s1", type: .photo))
        #expect(unchecked.searchPicksUnchecked == 1)
        #expect(unchecked.problems.isEmpty)

        let required = try await plan(f, decisions: pick, lookup: nil, requireLookup: true)
        #expect(required.searchPicksUnchecked == 1)
        #expect(required.problems == [problem(.searchPickUnchecked, e2, "P3")])
    }

    @Test func searchPickOfAVideoMustBeAVideo() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        var matches = f.matches
        let v1 = try #require(matches.results.firstIndex { $0.assetId == "V1" })
        matches.results[v1] = MatchResult(entryFile: e1, assetId: "V1", status: .review, candidates: ["im-v1"])
        let pick = decided(f, [review(e1, "V1", "im-s2", picked: MediaDecision.searchPick)])
        let video = try await plan(
            f, matches: matches, decisions: pick, lookup: FakeLookup([FakeLookup.asset(id: "im-s2", type: .video)]))
        #expect(video.action("V1") == .link(immichAssetId: "im-s2", type: .video))
        let image = try await plan(
            f, matches: matches, decisions: pick, lookup: FakeLookup([FakeLookup.asset(id: "im-s2", type: .image)]))
        #expect(image.problems == [problem(.searchPickWrongType, e1, "V1")])
    }

    @Test func searchPickIsLookedUpOnce() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let lookup = FakeLookup([FakeLookup.asset(id: "im-s1")])
        let p = try await plan(
            f,
            decisions: decided(
                f, [review(e2, "P2", "im-s1", picked: "search"), review(e2, "P3", "im-s1", picked: "search")]),
            lookup: lookup)
        #expect(p.action("P2") == .link(immichAssetId: "im-s1", type: .photo))
        #expect(p.action("P3") == .link(immichAssetId: "im-s1", type: .photo))
        #expect(await lookup.calls == ["im-s1"])
    }

    @Test func searchPickWithAnUnsafeIdIsNeverSent() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        for id in ["../users/me", "a b", "x?y", "", String(repeating: "a", count: 200)] {
            let lookup = FakeLookup([FakeLookup.asset(id: id)])
            let p = try await plan(f, decisions: decided(f, [review(e2, "P3", id, picked: "search")]), lookup: lookup)
            #expect(p.problems == [problem(.searchPickNotFound, e2, "P3")])
            #expect(await lookup.calls.isEmpty)
        }
    }

    @Test func lookupErrorsAreThrown() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let pick = decided(f, [review(e2, "P3", "im-s1", picked: "search")])
        await #expect(throws: ImmichError.unauthorized) {
            try await plan(f, decisions: pick, lookup: FakeLookup(failure: ImmichError.unauthorized))
        }
    }

    // MARK: Files that do not fit together

    @Test func decisionsForOtherMatchesRefused() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        var other = f.decisions
        other.matches = String(repeating: "0", count: 64)
        let p = try await plan(f, decisions: other)
        #expect(p.problems == [problem(.decisionsForOtherMatches)])
        // Its choices are ignored.
        #expect(p.action("P2") == .undecided)
        #expect(p.entry(e2)?.day == "2026-03-03")
        #expect(!p.isRunnable)
    }

    @Test func retryRefused() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        var matches = f.matches
        for i in matches.results.indices where ["P1", "P4"].contains(matches.results[i].assetId) {
            matches.results[i].retry = true
        }
        let p = try await plan(f, matches: matches, decisions: f.decisions)
        #expect(p.problems == [problem(.matchesRetry)])
    }

    @Test func matcherTooOldRefused() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        var old = f.matches
        old.matcherVersion = 3
        #expect(try await plan(f, matches: old, decisions: f.decisions).problems == [problem(.matcherTooOld)])
        var schema = f.matches
        schema.schema = 0
        #expect(try await plan(f, matches: schema, decisions: f.decisions).problems == [problem(.matcherTooOld)])
        #expect(try await plan(f, decisions: f.decisions).problems.isEmpty)
    }

    @Test func partialMatchesRefused() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        var matches = f.matches
        matches.results.removeAll { $0.assetId == "P4" }
        let p = try await plan(f, matches: matches, decisions: f.decisions)
        #expect(p.problems == [problem(.assetWithoutResult, e2, "P4")])
        #expect(p.action("P4") == .notImported(.undecided))
    }

    @Test func exportChangedRefused() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        var matches = f.matches
        matches.results.append(
            MatchResult(
                entryFile: "Entries/2026-03-09_Gone.html", assetId: "G9", status: .matched, immichAssetId: "im-g9"))
        let p = try await plan(f, matches: matches, decisions: f.decisions)
        #expect(p.problems == [problem(.resultWithoutAsset, "Entries/2026-03-09_Gone.html", "G9")])
    }

    @Test func allProblemsAreCollected() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        var matches = f.matches
        matches.matcherVersion = 2
        matches.results[0].retry = true
        matches.results.removeAll { $0.assetId == "P4" }
        let p = try await plan(f, matches: matches, decisions: nil, allowUndecided: false)
        #expect(p.problems == [
            problem(.matcherTooOld), problem(.matchesRetry), problem(.undecided, e2, "P2"),
            problem(.undecided, e2, "P3"), problem(.assetWithoutResult, e2, "P4"),
        ])
    }

    // MARK: Days

    @Test func dayDecisionMovesEntry() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(f, decisions: f.decisions)
        #expect(p.entry(e2)?.day == "2026-03-02")
        #expect(p.entry(e2)?.entry.day == "2026-03-03")
        #expect(p.entry(e1)?.day == "2026-03-02")
        #expect(p.entry(e3)?.day == "2026-03-05")
    }

    @Test func dayDecisionSameDayNoChange() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(
            f, decisions: decided(f, [], days: [DayDecision(entryFile: e2, from: "2026-03-03", to: "2026-03-03")]))
        #expect(p.entry(e2)?.day == "2026-03-03")
        #expect(p.problems.isEmpty && p.warnings.isEmpty)
    }

    @Test func dayDecisionTwoDaysAllowed() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(
            f,
            decisions: decided(
                f, [],
                days: [
                    DayDecision(entryFile: e3, from: "2026-03-05", to: "2026-03-03"),
                    DayDecision(entryFile: e1, from: "2026-03-02", to: "2026-04-12"),
                ]))
        #expect(p.entry(e3)?.day == "2026-03-03")
        #expect(p.entry(e1)?.day == "2026-04-12")
        #expect(p.problems.isEmpty)
    }

    /// Controller ruling F7: the decision whose `from` is the entry's day applies; one with
    /// another `from` is stale, a warning and not a refusal.
    @Test func dayDecisionWrongFromIsAWarning() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(
            f,
            decisions: decided(
                f, [],
                days: [
                    DayDecision(entryFile: e3, from: "2026-03-04", to: "2026-03-06"),
                    DayDecision(entryFile: e2, from: "2026-03-03", to: "2026-03-02"),
                    DayDecision(entryFile: e2, from: "2026-03-01", to: "2026-03-04"),
                ]))
        #expect(p.entry(e3)?.day == "2026-03-05")
        #expect(p.entry(e2)?.day == "2026-03-02")
        #expect(p.warnings == [problem(.dayDecisionWrongFrom, e2), problem(.dayDecisionWrongFrom, e3)])
        #expect(p.problems.isEmpty)
        #expect(p.isRunnable)
    }

    @Test func dayDecisionUnknownEntryRefused() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let gone = "Entries/2026-03-09_Gone.html"
        let p = try await plan(
            f,
            decisions: decided(
                f, [],
                days: [
                    DayDecision(entryFile: gone, from: "2026-03-09", to: "2026-03-08"),
                    DayDecision(entryFile: gone, from: "2026-03-09", to: "2026-03-10"),
                ]))
        #expect(p.problems == [problem(.dayDecisionUnknownEntry, gone)])
    }

    @Test func dayDecisionBadDayRefused() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        // DayWindow alone reads "+3" as 3: a day is digits and dashes only.
        for bad in ["2026-02-30", "tomorrow", "2026-3-2", "", "2026-+3-02", "+026-03-02", "2026-03-+2"] {
            let p = try await plan(
                f, decisions: decided(f, [], days: [DayDecision(entryFile: e2, from: "2026-03-03", to: bad)]))
            #expect(p.problems == [problem(.dayDecisionBadDay, e2)])
            #expect(p.entry(e2)?.day == "2026-03-03")
        }
    }

    // MARK: Kinds

    @Test func duplicateAssetIdNotImported() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        var entries = f.export.entries
        let old = entries[1]
        entries[1] = ExportEntry(
            sourceFile: old.sourceFile, day: old.day, fileDay: old.fileDay, title: old.title,
            assets: old.assets + [old.assets[0]])
        let export = ExportParseResult(root: f.export.root, entries: entries, issues: [])
        let p = try await plan(f, export: export, decisions: f.decisions)
        #expect(p.entry(e2)?.assets.map(\.action).first == .link(immichAssetId: "im-p2b", type: .photo))
        #expect(p.entry(e2)?.assets.map(\.action).last == .notImported(.duplicateAssetId))
        #expect(p.problems.isEmpty)
    }

    @Test func audioIsAttachment() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        #expect(try await plan(f, decisions: f.decisions).action("A1") == .attachment)
    }

    @Test func audioWithoutFileNotImported() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        try FileManager.default.removeItem(at: f.exportFolder.appendingPathComponent("Resources/AUDIO-0001.m4a"))
        #expect(try await plan(f, decisions: f.decisions).action("A1") == .notImported(.missingFile))

        // An audio item without any file.
        let entries = f.export.entries.map { e in
            ExportEntry(
                sourceFile: e.sourceFile, day: e.day, fileDay: e.fileDay, title: e.title,
                assets: e.assets.map {
                    $0.id == "A1" ? ExportAsset(id: "A1", kind: .audio, file: nil, sidecar: nil) : $0
                })
        }
        let export = ExportParseResult(root: f.export.root, entries: entries, issues: [])
        #expect(try await plan(f, export: export, decisions: f.decisions).action("A1") == .notImported(.missingFile))
    }

    @Test func nonMediaKindsAreContent() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(f, decisions: f.decisions)
        for id in ["M1", "W1", "MU1", "C1", "S1", "G1", "MA1"] { #expect(p.action(id) == .content) }
        // A workout icon too.
        let entry = ExportEntry(
            sourceFile: "Entries/2026-03-07_Gym.html", day: "2026-03-07", title: nil,
            assets: [ExportAsset(id: "WI1", kind: .workoutIcon, file: nil, sidecar: nil)])
        var matches = f.matches
        matches.results.append(MatchResult(entryFile: entry.sourceFile, assetId: "WI1", status: .skipped))
        let export = ExportParseResult(root: f.export.root, entries: f.export.entries + [entry], issues: [])
        #expect(try await plan(f, export: export, matches: matches, decisions: f.decisions).action("WI1") == .content)
    }

    @Test func unknownKindNotImported() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        #expect(try await plan(f, decisions: f.decisions).action("X1") == .notImported(.unknownKind))

        // A link, and media the matcher skipped (third-party media that is not an image or a video).
        let file = "Entries/2026-03-07_Odd.html"
        let entry = ExportEntry(
            sourceFile: file, day: "2026-03-07", title: nil,
            assets: [
                ExportAsset(id: "K1", kind: .link, file: nil, sidecar: nil),
                ExportAsset(id: "T1", kind: .thirdPartyMedia, file: "Resources/T1.pdf", sidecar: nil),
                ExportAsset(id: "PX", kind: .photo, file: "Resources/PX.jpeg", sidecar: nil),
            ])
        var matches = f.matches
        for id in ["K1", "T1", "PX"] {
            matches.results.append(MatchResult(entryFile: file, assetId: id, status: .skipped))
        }
        // A non-media kind that has a match result other than skipped.
        let workout = ExportEntry(
            sourceFile: "Entries/2026-03-08_Run.html", day: "2026-03-08", title: nil,
            assets: [ExportAsset(id: "W9", kind: .workoutRoute, file: nil, sidecar: nil)])
        matches.results.append(
            MatchResult(entryFile: workout.sourceFile, assetId: "W9", status: .matched, immichAssetId: "im-w9"))
        let export = ExportParseResult(root: f.export.root, entries: f.export.entries + [entry, workout], issues: [])
        let p = try await plan(f, export: export, matches: matches, decisions: f.decisions)
        for id in ["K1", "T1", "PX", "W9"] { #expect(p.action(id) == .notImported(.unknownKind)) }
        #expect(p.problems.isEmpty)
    }

    @Test func thirdPartyMediaTypeFromProbe() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let file = "Entries/2026-03-07_Apps.html"
        let entry = ExportEntry(
            sourceFile: file, day: "2026-03-07", title: nil,
            assets: [
                ExportAsset(id: "T1", kind: .thirdPartyMedia, file: "Resources/T1.mp4", sidecar: nil),
                ExportAsset(id: "T2", kind: .thirdPartyMedia, file: "Resources/T2.png", sidecar: nil),
                ExportAsset(id: "T3", kind: .thirdPartyMedia, file: "Resources/T3.mov", sidecar: nil),
                ExportAsset(id: "T4", kind: .thirdPartyMedia, file: "Resources/T4.mp4", sidecar: nil),
            ])
        var matches = f.matches
        matches.results += [
            MatchResult(entryFile: file, assetId: "T1", status: .matched, immichAssetId: "im-t1"),
            MatchResult(entryFile: file, assetId: "T2", status: .matched, immichAssetId: "im-t2"),
            MatchResult(entryFile: file, assetId: "T3", status: .matched, immichAssetId: "im-t3"),
            MatchResult(entryFile: file, assetId: "T4", status: .unmatched),
        ]
        let export = ExportParseResult(root: f.export.root, entries: f.export.entries + [entry], issues: [])
        let root = f.export.root
        let p = try await plan(f, export: export, matches: matches, decisions: f.decisions) { url in
            switch url.standardizedFileURL.path {
            case root.appendingPathComponent("Resources/T1.mp4").standardizedFileURL.path,
                root.appendingPathComponent("Resources/T4.mp4").standardizedFileURL.path:
                return MediaInfo(isVideo: true, width: 10, height: 10, duration: 2)
            case root.appendingPathComponent("Resources/T2.png").standardizedFileURL.path:
                return MediaInfo(isVideo: false, width: 10, height: 10, duration: nil)
            default:
                throw ProbeNotExpected()
            }
        }
        #expect(p.action("T1") == .link(immichAssetId: "im-t1", type: .video))
        #expect(p.action("T2") == .link(immichAssetId: "im-t2", type: .photo))
        // A probe error reads as a photo.
        #expect(p.action("T3") == .link(immichAssetId: "im-t3", type: .photo))
        #expect(p.action("T4") == .upload(type: .video))
    }

    @Test func noDecisionsFileIsEmptyDecisions() async throws {
        let f = try ImportFixtures.make()
        defer { f.remove() }
        let p = try await plan(f, decisions: nil, allowUndecided: false)
        #expect(p.action("P2") == .undecided)
        #expect(p.action("P3") == .undecided)
        #expect(p.action("P1") == .link(immichAssetId: "im-p1", type: .photo))
        #expect(p.entry(e2)?.day == "2026-03-03")
        #expect(p.undecided == [AssetRef(entryFile: e2, assetId: "P2"), AssetRef(entryFile: e2, assetId: "P3")])
        #expect(p.problems == [problem(.undecided, e2, "P2"), problem(.undecided, e2, "P3")])
        #expect(p.warnings.isEmpty)
    }

    @Test func assetRefKeyIsTheMatcherKey() {
        let ref = AssetRef(entryFile: e2, assetId: "A1")
        #expect(ref.key == Matcher.key(entryFile: e2, assetId: "A1"))
    }
}
