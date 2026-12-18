import AppleJournalExport
import Foundation
import MediaMatcher
import OpenJournalCore

/// Reads one Immich asset: the check of a pick from "Show more from Immich" before it is linked.
public protocol AssetLookup: Sendable {
    /// The asset, or nil when Immich has none with this id.
    func asset(id: String) async throws -> ImmichAsset?
}

extension ImmichClient: AssetLookup {}

/// One export asset, known by its entry file and its grid item id: the key of `matches.json`
/// and `decisions.json`.
public struct AssetRef: Codable, Hashable, Sendable {
    public let entryFile: String
    public let assetId: String

    public init(entryFile: String, assetId: String) {
        self.entryFile = entryFile
        self.assetId = assetId
    }

    /// `Matcher.key(entryFile:assetId:)`.
    public var key: String { Matcher.key(entryFile: entryFile, assetId: assetId) }
}

/// Why the import report lists an export asset.
public enum ReportReason: String, Codable, Sendable, CaseIterable {
    /// A review item without a choice: imported without a link (`--allow-undecided`).
    case undecided
    /// Not in Immich and not uploaded: imported without a link.
    case notInImmich
    /// Uploaded to Immich by the import, then linked.
    case uploaded
    /// Immich answered the upload with a duplicate that is in its trash, or in its Locked Folder
    /// (which the key cannot read): imported without a link, and not restored or moved. Restore it
    /// in Immich (or move it out of the Locked Folder), then run the import again with
    /// `--upload-unmatched` to link it. (Once purged from the trash, a rerun uploads it again.)
    case duplicateInTrash
    /// Left out by an `omit` choice.
    case omitted
    /// A second link to an Immich asset the entry already has: left out.
    case duplicateLink
    /// A second asset with the same id in one entry: left out (the first one is imported).
    case duplicateAssetId
    /// A map without a usable visit: no place.
    case mapWithoutPlaces
    /// A map visit outside ±90/±180 degrees or not finite: left out.
    case badCoordinates
    /// A workout, activity, music, contact or state of mind without readable details: no extra.
    case noDetails
    /// A kind the import cannot carry: an unknown kind, a link, or media that the matcher skipped
    /// (third-party media that is not an image or a video).
    case unknownKind
    /// An audio item whose file is not in the export.
    case missingFile
    /// An audio file larger than an attachment can be.
    case attachmentTooLarge
    /// An audio file whose attachment id the server already holds with other bytes (an earlier
    /// import stored another file under it, or the stored bytes do not open; an id names one
    /// attachment only): its entry is not sent (outcome `conflict`).
    case attachmentChanged
}

/// One line of the import report about an export asset (or an entry, when `assetId` is nil).
public struct ReportItem: Codable, Equatable, Sendable {
    public let entryFile: String
    public let assetId: String?
    /// The `AssetKind` raw value.
    public let kind: String?
    public let reason: ReportReason

    public init(entryFile: String, assetId: String?, kind: String?, reason: ReportReason) {
        self.entryFile = entryFile
        self.assetId = assetId
        self.kind = kind
        self.reason = reason
    }
}

/// What the import does with one export asset.
public enum AssetAction: Equatable, Sendable {
    /// Link this Immich asset.
    case link(immichAssetId: String, type: MediaType)
    /// Not in Immich: upload the export file (with `--upload-unmatched`), then link it.
    case upload(type: MediaType)
    /// An audio file: an encrypted attachment of the entry.
    case attachment
    /// A map (places) or a workout, activity, music, contact or state of mind (an extra), read
    /// from its sidecar.
    case content
    /// Left out by an `omit` choice.
    case omit
    /// A review item without a choice: not linked.
    case undecided
    /// Not imported, for this reason. A plan with problems also uses
    /// `.notImported(.undecided)` for an asset whose result or choice is refused.
    case notImported(ReportReason)
}

public struct ResolvedAsset: Equatable, Sendable {
    public let asset: ExportAsset
    public let action: AssetAction

    public init(asset: ExportAsset, action: AssetAction) {
        self.asset = asset
        self.action = action
    }
}

public struct ResolvedEntry: Equatable, Sendable {
    public let entry: ExportEntry
    /// `yyyy-MM-dd`: the entry's day after the day choices.
    public let day: String
    /// Every asset of the entry, in export order.
    public let assets: [ResolvedAsset]

    public init(entry: ExportEntry, day: String, assets: [ResolvedAsset]) {
        self.entry = entry
        self.day = day
        self.assets = assets
    }
}

/// Why the import refuses a plan (in `ImportPlan.problems`), or a note about it that does not
/// stop it (in `ImportPlan.warnings`). `entryFile` and `assetId` say where, when it is one entry
/// or one asset.
public struct PlanProblem: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// `matches.json` is from a matcher older than version 4, or of another schema.
        case matcherTooOld
        /// Some results are marked `retry`: run `match` again first.
        case matchesRetry
        /// `decisions.json` was made for another `matches.json`: its choices are ignored.
        case decisionsForOtherMatches
        /// An export asset has no result (a `match --limit` run, or the export changed).
        case assetWithoutResult
        /// A result is for an asset that is not in the export (the export changed).
        case resultWithoutAsset
        /// A choice is for an asset that has no result.
        case decisionWithoutResult
        /// A choice of a kind that does not fit the result (`review` on a match, `override` on
        /// a review item, any choice but `omit` on an unmatched or skipped asset).
        case decisionStatusMismatch
        /// A choice names an Immich asset that is not among the result's candidates.
        case decisionAssetNotCandidate
        /// A pick from "Show more from Immich" that Immich does not have, or has in the trash.
        case searchPickNotFound
        /// A pick from "Show more from Immich" that is a photo for a video, or a video for a photo.
        case searchPickWrongType
        /// A pick from "Show more from Immich" that could not be checked (no Immich read key).
        case searchPickUnchecked
        /// A day choice for an entry file that is not in the export.
        case dayDecisionUnknownEntry
        /// A warning: a day choice made for another day of the entry (stale); it is not used.
        case dayDecisionWrongFrom
        /// A day choice whose new day is not a valid `yyyy-MM-dd` date.
        case dayDecisionBadDay
        /// A review item without a choice (without `--allow-undecided`).
        case undecided
        /// The entry would change although `matches.json`, `decisions.json` and the time zone
        /// are those of its last import (a new or incomplete export, or another tool version);
        /// without `--allow-content-change` (see `ImportInputs`).
        case contentChanged
        /// The export has more parse issues of some kind than at the last commit run (for
        /// example missing media files); without `--allow-content-change`.
        case exportIssuesGrew
    }

    public let kind: Kind
    public let entryFile: String?
    public let assetId: String?

    public init(kind: Kind, entryFile: String? = nil, assetId: String? = nil) {
        self.kind = kind
        self.entryFile = entryFile
        self.assetId = assetId
    }
}

/// The import plan: one action per export asset and the day of every entry, or the problems
/// that make the import refuse.
public struct ImportPlan: Equatable, Sendable {
    /// Every export entry, in export order.
    public var entries: [ResolvedEntry]
    /// Every reason to refuse, all of them (never only the first).
    public var problems: [PlanProblem]
    /// Notes that do not stop the import (stale day choices).
    public var warnings: [PlanProblem]
    /// The review items without a choice, in export order.
    public var undecided: [AssetRef]
    /// Picks from "Show more from Immich" linked without a check (no lookup).
    public var searchPicksUnchecked: Int

    public var isRunnable: Bool { problems.isEmpty }

    public init(
        entries: [ResolvedEntry], problems: [PlanProblem] = [], warnings: [PlanProblem] = [],
        undecided: [AssetRef] = [], searchPicksUnchecked: Int = 0
    ) {
        self.entries = entries
        self.problems = problems
        self.warnings = warnings
        self.undecided = undecided
        self.searchPicksUnchecked = searchPicksUnchecked
    }
}
