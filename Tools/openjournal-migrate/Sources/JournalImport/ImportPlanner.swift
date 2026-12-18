import AppleJournalExport
import Foundation
import MediaMatcher
import OpenJournalCore

/// Turns `matches.json`, `decisions.json` and the parsed export into an `ImportPlan`: one action
/// per export asset and the day of every entry, or every problem that makes the import refuse.
/// It reads only the export files (audio files exist, the probe of third-party media) and, for a
/// pick from "Show more from Immich", `lookup`; it writes nothing.
public enum ImportPlanner {
    /// The oldest matcher whose `matches.json` the import accepts.
    public static let minimumMatcherVersion = 4

    /// The plan. `matchesSHA` is the SHA-256 (hex) of the `matches.json` bytes; `decisions` is
    /// `decisions.json` decoded as it is (nil when there is none), never through
    /// `DecisionStore.load`, which writes a backup. `lookup` checks search picks; without it they
    /// are linked unchecked (`searchPicksUnchecked`), and with `requireLookup` each one is also a
    /// `searchPickUnchecked` problem. `probe` tells a video from a photo for third-party media.
    /// Throws only the errors of `lookup` (network, `ImmichError`).
    public static func plan(
        export: ExportParseResult, matches: MatchFile, matchesSHA: String, decisions: DecisionsFile?,
        allowUndecided: Bool, lookup: (any AssetLookup)?, requireLookup: Bool,
        probe: (URL) async throws -> MediaInfo = { try await MediaProbe.probe($0) }
    ) async throws -> ImportPlan {
        var problems: [PlanProblem] = []
        if matches.schema != MatchFile.currentSchema || matches.matcherVersion < minimumMatcherVersion {
            problems.append(PlanProblem(kind: .matcherTooOld))
        }
        if matches.results.contains(where: \.retry) {
            problems.append(PlanProblem(kind: .matchesRetry))
        }
        var media: [MediaDecision] = []
        var days: [DayDecision] = []
        if let decisions {
            if decisions.matches == matchesSHA {
                media = decisions.media
                days = decisions.days
            } else {
                problems.append(PlanProblem(kind: .decisionsForOtherMatches))
            }
        }

        let results = MatchStore.index(matches.results)
        // The last choice for a key wins, as in the review (`ReviewState.choice`).
        var choices: [String: MediaDecision] = [:]
        for d in media { choices[Matcher.key(entryFile: d.entryFile, assetId: d.assetId)] = d }
        let dayPlan = planDays(export.entries, days)

        var resolver = Resolver(root: export.root, lookup: lookup, requireLookup: requireLookup)
        var entries: [ResolvedEntry] = []
        var undecided: [AssetRef] = []
        var exportKeys = Set<String>()
        for entry in export.entries {
            var assets: [ResolvedAsset] = []
            for asset in entry.assets {
                let ref = AssetRef(entryFile: entry.sourceFile, assetId: asset.id)
                let action: AssetAction
                if !exportKeys.insert(ref.key).inserted {
                    // The matcher and the review use the first asset of a key.
                    action = .notImported(.duplicateAssetId)
                } else if let result = results[ref.key] {
                    action = try await resolver.action(
                        for: asset, ref: ref, result: result, choice: choices[ref.key], probe: probe)
                } else {
                    action = resolver.refuse(.assetWithoutResult, ref)
                }
                if action == .undecided {
                    undecided.append(ref)
                    if !allowUndecided { resolver.problems.append(ref.problem(.undecided)) }
                }
                assets.append(ResolvedAsset(asset: asset, action: action))
            }
            entries.append(
                ResolvedEntry(entry: entry, day: dayPlan.days[entry.sourceFile] ?? entry.day, assets: assets))
        }
        problems += resolver.problems

        var reported = Set<String>()
        for r in matches.results {
            let ref = AssetRef(entryFile: r.entryFile, assetId: r.assetId)
            if !exportKeys.contains(ref.key), reported.insert(ref.key).inserted {
                problems.append(ref.problem(.resultWithoutAsset))
            }
        }
        reported = []
        for d in media {
            let ref = AssetRef(entryFile: d.entryFile, assetId: d.assetId)
            if results[ref.key] == nil, reported.insert(ref.key).inserted {
                problems.append(ref.problem(.decisionWithoutResult))
            }
        }
        problems += dayPlan.problems

        return ImportPlan(
            entries: entries, problems: problems, warnings: dayPlan.warnings, undecided: undecided,
            searchPicksUnchecked: resolver.unchecked)
    }

    // MARK: Days

    /// The new day of each moved entry, by entry file. The choice that applies to an entry is
    /// the last one whose `from` is the entry's day, as in the review; one with another `from`
    /// was made for another day of the entry: it is stale, a warning, and not used. `to` may be
    /// any valid day (equal to `from`: no change).
    private static func planDays(
        _ entries: [ExportEntry], _ days: [DayDecision]
    ) -> (days: [String: String], problems: [PlanProblem], warnings: [PlanProblem]) {
        let entryDays = Dictionary(entries.map { ($0.sourceFile, $0.day) }, uniquingKeysWith: { a, _ in a })
        var applies: [String: DayDecision] = [:]
        var stale = Set<String>()
        var unknown: [String] = []
        for d in days {
            guard let day = entryDays[d.entryFile] else {
                if !unknown.contains(d.entryFile) { unknown.append(d.entryFile) }
                continue
            }
            if d.from == day {
                applies[d.entryFile] = d
            } else {
                stale.insert(d.entryFile)
            }
        }
        var moved: [String: String] = [:]
        var problems: [PlanProblem] = []
        var warnings: [PlanProblem] = []
        for entry in entries {
            if stale.contains(entry.sourceFile) {
                warnings.append(PlanProblem(kind: .dayDecisionWrongFrom, entryFile: entry.sourceFile))
            }
            guard let d = applies[entry.sourceFile] else { continue }
            // Digits and dashes only: `DayWindow` reads "+3" as a number.
            if !d.to.allSatisfy({ ("0"..."9").contains($0) || $0 == "-" }) || (try? DayWindow(day: d.to)) == nil {
                problems.append(PlanProblem(kind: .dayDecisionBadDay, entryFile: entry.sourceFile))
            } else {
                moved[entry.sourceFile] = d.to
            }
        }
        problems += unknown.map { PlanProblem(kind: .dayDecisionUnknownEntry, entryFile: $0) }
        return (moved, problems, warnings)
    }
}

extension AssetRef {
    fileprivate func problem(_ kind: PlanProblem.Kind) -> PlanProblem {
        PlanProblem(kind: kind, entryFile: entryFile, assetId: assetId)
    }
}

/// The action of each asset; collects the problems of the asset choices.
private struct Resolver {
    let root: URL
    let lookup: (any AssetLookup)?
    let requireLookup: Bool
    var problems: [PlanProblem] = []
    var unchecked = 0
    /// Answers of `lookup` by Immich id (nil: Immich has no such asset), so each id is asked once.
    var lookups: [String: ImmichAsset?] = [:]

    private enum Choice {
        case link(String)
        case upload
        case searchPick(String)
    }

    /// Records `kind` for the asset; the asset is then not imported (the plan is refused anyway).
    mutating func refuse(_ kind: PlanProblem.Kind, _ ref: AssetRef) -> AssetAction {
        problems.append(ref.problem(kind))
        return .notImported(.undecided)
    }

    mutating func action(
        for asset: ExportAsset, ref: AssetRef, result r: MatchResult, choice d: MediaDecision?,
        probe: (URL) async throws -> MediaInfo
    ) async throws -> AssetAction {
        let choice: Choice
        switch (r.status, d?.kind) {
        case (_, .omit?):
            // `omit` wins for any status.
            return .omit
        case (.matched, nil):
            choice = r.immichAssetId.map(Choice.link) ?? .upload
        case (.matched, .override?):
            if let id = d?.immichAssetId {
                guard id == r.immichAssetId || r.candidates.contains(id) else {
                    return refuse(.decisionAssetNotCandidate, ref)
                }
                choice = .link(id)
            } else {
                choice = .upload
            }
        case (.review, nil):
            // `suggested` is only the review page's preselection, never a choice.
            return .undecided
        case (.review, .review?):
            if let id = d?.immichAssetId {
                if r.candidates.contains(id) {
                    choice = .link(id)
                } else if d?.picked == MediaDecision.searchPick {
                    choice = .searchPick(id)
                } else {
                    return refuse(.decisionAssetNotCandidate, ref)
                }
            } else {
                choice = .upload
            }
        case (.unmatched, nil):
            choice = .upload
        case (.skipped, nil):
            return skipped(asset)
        default:
            return refuse(.decisionStatusMismatch, ref)
        }

        guard let type = await mediaType(of: asset, probe: probe) else { return .notImported(.unknownKind) }
        switch choice {
        case .link(let id):
            return .link(immichAssetId: id, type: type)
        case .upload:
            // Only the still of a Live Photo is in the export.
            return .upload(type: type == .livePhoto ? .photo : type)
        case .searchPick(let id):
            return try await searchPick(id, type: type, ref: ref)
        }
    }

    /// A skipped result: audio becomes an attachment, the non-media kinds become content (places
    /// and extras), and anything else cannot be imported.
    private func skipped(_ asset: ExportAsset) -> AssetAction {
        switch asset.kind {
        case .audio:
            var isDirectory: ObjCBool = false
            guard let file = asset.file,
                FileManager.default.fileExists(
                    atPath: root.appendingPathComponent(file).path, isDirectory: &isDirectory),
                !isDirectory.boolValue
            else { return .notImported(.missingFile) }
            return .attachment
        case .workoutIcon, .workoutRoute, .motionActivity, .music, .contact, .stateOfMind, .multiPinMap,
            .genericMap:
            return .content
        case .photo, .livePhoto, .video, .thirdPartyMedia, .link, .unknown:
            return .notImported(.unknownKind)
        }
    }

    /// The journal media type of an export asset, nil for a kind that is not media. Third-party
    /// media is a video when the probe reads its file as one, else a photo (also on a probe error).
    private func mediaType(of asset: ExportAsset, probe: (URL) async throws -> MediaInfo) async -> MediaType? {
        switch asset.kind {
        case .photo: return .photo
        case .livePhoto: return .livePhoto
        case .video: return .video
        case .thirdPartyMedia:
            guard let file = asset.file else { return .photo }
            let info = try? await probe(root.appendingPathComponent(file))
            return info?.isVideo == true ? .video : .photo
        default: return nil
        }
    }

    /// A pick from "Show more from Immich": Immich must have it, out of the trash, with the export
    /// asset's type (a video for a video, an image for anything else).
    private mutating func searchPick(_ id: String, type: MediaType, ref: AssetRef) async throws -> AssetAction {
        // Immich ids are UUIDs: anything else is never sent in a URL path.
        guard Self.isAssetId(id) else { return refuse(.searchPickNotFound, ref) }
        guard let lookup else {
            unchecked += 1
            if requireLookup { problems.append(ref.problem(.searchPickUnchecked)) }
            return .link(immichAssetId: id, type: type)
        }
        let found: ImmichAsset?
        if let answer = lookups[id] {
            found = answer
        } else {
            found = try await lookup.asset(id: id)
            lookups[id] = .some(found)
        }
        guard let asset = found, !asset.isTrashed else { return refuse(.searchPickNotFound, ref) }
        guard asset.type == (type == .video ? .video : .image) else { return refuse(.searchPickWrongType, ref) }
        return .link(immichAssetId: id, type: type)
    }

    /// 1 to 64 ASCII letters, digits and dashes.
    static func isAssetId(_ id: String) -> Bool {
        (1...64).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}
