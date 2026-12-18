import AppleJournalExport
import Foundation
import OpenJournalCore

/// The end-of-run numbers, over the results of the export's own assets.
public struct RunSummary: Sendable {
    /// The results that belong to assets of the export, in export order.
    public let results: [MatchResult]
    public let counts: MatchCounts
    /// Matchable assets without a sidecar date.
    public let undated: Int
    /// Results that failed for a passing reason (network, sleep, a busy server); a rerun retries them.
    public let retryable: Int
    /// Immich assets without a thumbnail; a rerun cannot fix these.
    public let missingThumbnails: Int
    /// Results that could not be compared because a candidate has no Immich thumbnail.
    public let noThumbnail: Int
    public let parseIssues: Int
    /// Earlier results were made under other rules or thresholds and were all matched again.
    public let rescoredAll: Bool

    public init(
        export: ExportParseResult, results: [MatchResult], missingThumbnails: Int,
        rescoredAll: Bool = false
    ) {
        let byKey = MatchStore.index(results)
        var mine: [MatchResult] = []
        var undated = 0
        var used = Set<String>()
        for entry in export.entries {
            for asset in entry.assets {
                let key = Matcher.key(entryFile: entry.sourceFile, assetId: asset.id)
                guard used.insert(key).inserted, let r = byKey[key] else { continue }
                mine.append(r)
                if r.status != .skipped, asset.sidecar?.date == nil { undated += 1 }
            }
        }
        self.results = mine
        counts = MatchCounts(mine)
        self.undated = undated
        retryable = mine.filter(\.retry).count
        noThumbnail = mine.filter { $0.note == "thumbnail missing" }.count
        self.missingThumbnails = missingThumbnails
        parseIssues = export.issues.count
        self.rescoredAll = rescoredAll
    }

    public var lines: [String] {
        let c = counts
        let rules =
            rescoredAll
            ? ["Matching rules or thresholds changed since the last run: every item was matched again."]
            : []
        return rules + [
            "Assets: \(c.total)  matched \(c.matched)  review \(c.review)  unmatched \(c.unmatched)  skipped \(c.skipped)",
            "Matched by time \(c.byTime), by time and picture \(c.byTimeAndPicture), by shifted time \(c.byTimeShifted), by picture \(c.byPicture)",
            "No sidecar date: \(undated)",
            "Parse issues: \(parseIssues) (parse-issues.json)",
            retryable > 0
                ? "\(retryable) items failed temporarily; run the same command again to retry them."
                : "0 items failed temporarily.",
            noThumbnail > 0 || missingThumbnails > 0
                ? "\(noThumbnail) items could not be compared: \(missingThumbnails) Immich thumbnails are missing. A rerun cannot fix these."
                : "0 Immich thumbnails are missing.",
        ]
    }
}

/// One cheap check of the address and the key before a run of hours.
public enum Preflight {
    /// Runs one day search and fetches one thumbnail. Nil when both look right; otherwise
    /// the message to print. Messages hold no address, key, id or file name.
    public static func check(
        day: String, source: CandidateSource, client: ImmichClient, session: URLSession
    ) async -> String? {
        do {
            let assets = try await source.assets(day: day)
            guard let id = assets.first?.id else { return nil }
            let (data, response) = try await session.data(
                for: client.thumbnailRequest(id: id, size: .thumbnail), delegate: RedirectGuard.sameOrigin)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200..<300:
                return MediaFrames.looksLikeImage(data)
                    ? nil : "Immich did not return an image. Check the address and the key."
            case 401, 403:
                return "Immich refused to send thumbnails (HTTP \(status)). The API key needs the asset.view permission."
            default:
                // A missing thumbnail (404) is no reason to stop.
                return nil
            }
        } catch ImmichError.unauthorized {
            return "Immich refused the API key."
        } catch ImmichError.forbidden {
            return "Immich refused the search. The API key needs the asset.read permission."
        } catch let error as URLError {
            return "Cannot reach Immich (URL error \(error.code.rawValue))."
        } catch {
            return "Immich search failed: \(type(of: error))."
        }
    }
}
