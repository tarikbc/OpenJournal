import Foundation
import OpenJournalCore

/// The Immich searches that pending links need. The media layer's `ImmichEndpoint` (`ImmichMedia.endpoint`: the
/// address from the selector with the failover, on the session without a URL cache) is the real one; tests use fakes.
protocol ImmichAssetSearch: Sendable {
    /// The assets that have these checksums (base64 SHA-1), by checksum. Trashed assets are left out.
    func assets(withChecksums checksums: [String]) async throws -> [String: ImmichAsset]
    /// The assets taken on the window's local day. Trashed assets are left out.
    func assets(on window: DayWindow) async throws -> [ImmichAsset]
}

extension FailoverEndpoint: ImmichAssetSearch where Client == ImmichClient {
    func assets(withChecksums checksums: [String]) async throws -> [String: ImmichAsset] {
        try await perform { try await $0.assets(withChecksums: checksums) }
    }

    func assets(on window: DayWindow) async throws -> [ImmichAsset] {
        try await perform { try await $0.assets(on: window) }
    }
}

/// The rules that tie a photo on this iPhone to an Immich asset when the checksums differ.
enum ImmichMatch {
    /// The largest gap between the iPhone's capture time and Immich's `fileCreatedAt` for the same photo.
    static let timeTolerance: TimeInterval = 1

    /// A photo or Live Photo is an Immich image; a video is an Immich video.
    static func isSameKind(_ type: MediaType, _ immich: ImmichAssetType) -> Bool {
        switch type {
        case .photo, .livePhoto: immich == .image
        case .video: immich == .video
        }
    }

    static func isSameKind(_ a: MediaType, _ b: MediaType) -> Bool {
        (a == .video) == (b == .video)
    }

    /// The same pixel size, in either orientation (a rotation flag can swap width and height on one side).
    static func isSameSize(_ width: Int, _ height: Int, _ otherWidth: Int, _ otherHeight: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        return (width == otherWidth && height == otherHeight) || (width == otherHeight && height == otherWidth)
    }

    /// The Immich assets taken within `timeTolerance` of `capturedAt`, of the same kind and pixel size. An asset
    /// without a size never matches.
    static func candidates(
        capturedAt: Date, width: Int, height: Int, type: MediaType, in assets: [ImmichAsset]
    ) -> [ImmichAsset] {
        assets.filter { asset in
            guard isSameKind(type, asset.type), let assetWidth = asset.width, let assetHeight = asset.height else {
                return false
            }
            return isSameSize(width, height, assetWidth, assetHeight)
                && abs(asset.fileCreatedAt.timeIntervalSince(capturedAt)) <= timeTolerance
        }
    }

    /// True for a base64 SHA-1 (20 bytes). Anything else is never sent to Immich.
    static func isChecksum(_ value: String) -> Bool {
        Data(base64Encoded: value)?.count == 20
    }
}

/// Links photos that were still on this iPhone when they were added (pending links) to their Immich assets, once the
/// Immich app has backed them up. The app runs it after every sync (the unlock starts one).
///
/// For each pending link in the shown entries: the Immich asset with the same SHA-1, else the one Immich asset taken
/// within 1 s with the same kind and pixel size (left pending when Immich has more than one, when that asset has the
/// checksum of another pending photo, or when this iPhone cannot confirm it: it must see the whole library, still have
/// the photo, and have no second such photo). A match whose Immich asset is in the entry already is left pending, so
/// no entry links one photo twice. Each entry with a match is saved through `JournalRepository.save(_:original:)` with
/// the entry as shown at that moment as `original`, so an edit that reached the store meanwhile is never overwritten:
/// the save becomes a copy and both versions stay.
///
/// An entry whose server revision this app cannot read (`JournalRepository.hasUnreadableRevision`) is skipped: its
/// save could only make a copy. An entry open in the editor (`isOpen`) is skipped too, so the editor's next save never
/// becomes a copy; it is linked on a later run. It only ever changes a link from pending to `.immich(assetId:)`, on a confirmed match,
/// and keeps the type and the caption. It never removes a link. Immich offline: it changes nothing (the next sync tries again). Nothing here logs
/// identifiers, checksums or entry content.
@MainActor
struct PendingResolver {
    struct Report: Equatable, Sendable {
        /// Pending links in the shown entries when the run started.
        var pending = 0
        /// Links changed from pending to Immich.
        var resolved = 0
        /// Entries saved.
        var saved = 0
        /// Saves that became a copy because the stored entry had changed.
        var copies = 0
        /// Immich could not be asked: nothing changed.
        var immichOffline = false
        /// Entries with pending links left alone: the server holds a revision of them that this app cannot read.
        var skipped = 0
        /// Entries with pending links left alone because they are open in the editor (a later run links them).
        var open = 0
        /// Pending links left pending because their Immich asset is in the entry already (one photo twice).
        var alreadyInEntry = 0
    }

    let search: any ImmichAssetSearch
    /// Tells a burst apart: with more than one similar photo on this iPhone, a time match is not trusted.
    var library: LibraryPhotos?
    /// The second zone for a photo's local day, after the entry's.
    var timeZone: TimeZone = .current
    /// True for an entry open in the editor now. Such an entry is left alone: a save here would make the editor's next
    /// save a conflict copy. The app runs the resolver again after the editor closes.
    var isOpen: @MainActor (UUID) -> Bool = { _ in false }

    private struct Wanted {
        var type: MediaType
        var days: Set<String> = []
    }

    func resolve(in repository: JournalRepository) async -> Report {
        var report = Report()
        var withPending: [Entry] = []
        for entry in repository.entries {
            var count = 0
            for ref in entry.media { if case .pending = ref.link { count += 1 } }
            report.pending += count
            if count > 0 { withPending.append(entry) }
        }
        // An entry whose server revision this app cannot read shows its older version, and a save of it always
        // becomes a copy: changing it would add a copy on every run. It is left alone until it reads again.
        var wanted: [PendingPhoto: Wanted] = [:]
        var entryIDs: [UUID] = []
        for entry in withPending {
            if isOpen(entry.id) {
                report.open += 1
                continue
            }
            if await repository.hasUnreadableRevision(entry.id) {
                report.skipped += 1
                continue
            }
            entryIDs.append(entry.id)
            for ref in entry.media {
                guard case .pending(let photo) = ref.link else { continue }
                wanted[photo, default: Wanted(type: ref.type)].days.formUnion(days(of: photo, entry: entry))
            }
        }
        guard !wanted.isEmpty else { return report }

        // 1. The same file.
        let checksums = Set(wanted.keys.map(\.sha1Base64).filter(ImmichMatch.isChecksum)).sorted()
        let byChecksum: [String: ImmichAsset]
        do {
            byChecksum = checksums.isEmpty ? [:] : try await search.assets(withChecksums: checksums)
        } catch {
            report.immichOffline = true
            return report
        }
        var matches: [PendingPhoto: String] = [:]
        for photo in wanted.keys {
            if let asset = byChecksum[photo.sha1Base64], ImmichMedia.isAssetId(asset.id) { matches[photo] = asset.id }
        }

        // 2. The same capture time and pixel size, only when this iPhone can rule out a burst twin: it sees the whole
        // library and still has the photo (`LibraryPhotos.confirmsTimeMatch`). Otherwise the photo stays pending.
        let claimed = Set(matches.values)
        let canConfirm = library?.access() == .full
        let rest = canConfirm ? wanted.filter { matches[$0.key] == nil } : [:]
        var dayAssets: [String: [ImmichAsset]] = [:]
        for day in Set(rest.values.flatMap(\.days)).sorted() {
            guard !Task.isCancelled, let window = try? DayWindow(day: day) else { continue }
            // A failed day search leaves its photos pending.
            if let assets = try? await search.assets(on: window) { dayAssets[day] = assets }
        }
        for (photo, info) in rest {
            var seen = Set<String>()
            let pool = info.days.sorted().flatMap { dayAssets[$0] ?? [] }.filter { seen.insert($0.id).inserted }
            let candidates = ImmichMatch.candidates(
                capturedAt: photo.capturedAt, width: photo.pixelWidth, height: photo.pixelHeight, type: info.type,
                in: pool)
            guard candidates.count == 1, let asset = candidates.first, ImmichMedia.isAssetId(asset.id),
                !claimed.contains(asset.id), let library,
                await library.confirmsTimeMatch(for: photo, type: info.type)
            else { continue }
            matches[photo] = asset.id
        }
        guard !matches.isEmpty else { return report }

        // 3. Save each entry on top of what is shown now.
        for id in entryIDs {
            guard !Task.isCancelled, !repository.isClosed else { break }
            // A pull during this run may have marked it.
            if await repository.hasUnreadableRevision(id) {
                report.skipped += 1
                continue
            }
            // The editor may have opened it during this run. Checked right before the save, with no wait between.
            if isOpen(id) {
                report.open += 1
                continue
            }
            guard !repository.isClosed,
                let current = repository.entries.first(where: { $0.id == id })
            else { continue }
            var updated = current
            var changed = 0
            var linked = Set(updated.media.compactMap { ref -> String? in
                if case .immich(let id) = ref.link { id } else { nil }
            })
            for index in updated.media.indices {
                guard case .pending(let photo) = updated.media[index].link, let assetId = matches[photo] else {
                    continue
                }
                // The entry has this Immich asset already (added again from Immich, or a second pending link to the
                // same file): one photo twice in an entry. This link stays pending.
                guard linked.insert(assetId).inserted else {
                    report.alreadyInEntry += 1
                    continue
                }
                updated.media[index].link = .immich(assetId: assetId)
                changed += 1
            }
            guard changed > 0 else { continue }
            do {
                let saved = try await repository.save(updated, original: current)
                report.resolved += changed
                report.saved += 1
                if saved.id != current.id { report.copies += 1 }
            } catch {
                // Locked: stop. Any other failure leaves this entry pending for the next run.
                if repository.isClosed { break }
            }
        }
        return report
    }

    /// The local days the photo can sit on in Immich: in the entry's time zone and in `timeZone`.
    private func days(of photo: PendingPhoto, entry: Entry) -> Set<String> {
        var zones = [timeZone]
        if let zone = TimeZone(identifier: entry.timeZone) { zones.append(zone) }
        return Set(zones.map { Self.day(of: photo.capturedAt, in: $0) })
    }

    static func day(of date: Date, in zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }
}
