import AppleJournalExport
import Foundation
import OpenJournalCore

/// An audio file to seal and store as an attachment before its entry is stored.
public struct PendingAttachment: Equatable, Sendable {
    public let ref: AttachmentRef
    /// The export file (plain).
    public let file: URL

    public init(ref: AttachmentRef, file: URL) {
        self.ref = ref
        self.file = file
    }
}

/// One OpenJournal entry made from one export entry.
public struct BuiltEntry: Equatable, Sendable {
    public var entry: Entry
    /// The entry's attachments with their files, in `entry.attachments` order.
    public var attachments: [PendingAttachment]
    /// Notes for the report about assets of this entry, in asset order.
    public var items: [ReportItem]

    public init(entry: Entry, attachments: [PendingAttachment], items: [ReportItem]) {
        self.entry = entry
        self.attachments = attachments
        self.items = items
    }
}

/// Why an entry cannot be built. The cases hold no file name or text (the console may show them).
public enum EntryBuildError: Error, Equatable, Sendable {
    /// The entry's HTML file cannot be read.
    case entryFileUnreadable
    /// The entry's HTML cannot be parsed.
    case bodyUnreadable
    /// The entry's day is not a valid `yyyy-MM-dd` date.
    case badDay
}

/// Builds OpenJournal entries from the import plan. Pure: it reads the export and writes nothing.
///
/// - `id` = `ids.entryID(sourceFile:)`; `day` = the plan's day; `timeZone` = this builder's zone;
///   `title` = the export title, trimmed (nil when empty); `body` = `BodyMarkdown` of the entry
///   page; `source` = `apple-journal:<entry file>` (the NFC form, as the ids use it); `updatedAt` =
///   `createdAt`; `schemaVersion` 1.
/// - `createdAt` = the earliest sidecar date of the assets whose action is link, upload,
///   attachment or undecided; else 21:00 of the day in the time zone.
/// - Media in asset order (`link`, and `upload` when `uploaded` has its id); an Immich id is linked
///   once (`duplicateLink`). Places from map visits, extras through `ExtraText`, audio as
///   attachments with derived ids. Every asset that is not carried in full gets a report item.
public struct EntryBuilder: Sendable {
    public let exportRoot: URL
    public let timeZone: TimeZone
    /// The id derivation (it holds the id key, never printed).
    public let ids: ImportIDs

    /// The bytes a sealed attachment adds to its plain size: 7 header + 12 nonce + 16 tag.
    static let sealOverhead = 35

    public init(exportRoot: URL, timeZone: TimeZone, ids: ImportIDs) {
        self.exportRoot = exportRoot
        self.timeZone = timeZone
        self.ids = ids
    }

    /// Builds the entry. `uploaded` maps `AssetRef.key` to the Immich id of an uploaded asset.
    /// `inTrash` holds the keys of assets whose upload got a duplicate in the Immich trash: not
    /// linked, they are noted `duplicateInTrash` (not `notInImmich`). Throws `EntryBuildError` only.
    public func build(
        _ resolved: ResolvedEntry, uploaded: [String: String], inTrash: Set<String> = []
    ) throws -> BuiltEntry {
        let file = resolved.entry.sourceFile
        guard let html = try? Data(contentsOf: exportRoot.appendingPathComponent(file)) else {
            throw EntryBuildError.entryFileUnreadable
        }
        guard let body = try? BodyMarkdown.markdown(entryHTML: html) else { throw EntryBuildError.bodyUnreadable }
        guard let evening = localTime(hour: 21, day: resolved.day) else { throw EntryBuildError.badDay }

        var parts = Parts(entryFile: file)
        var earliest: Date?
        func carries(_ asset: ExportAsset) {
            guard let date = asset.sidecar?.date else { return }
            if earliest.map({ date < $0 }) ?? true { earliest = date }
        }

        for resolvedAsset in resolved.assets {
            let asset = resolvedAsset.asset
            switch resolvedAsset.action {
            case .link(let immichId, let type):
                carries(asset)
                if !parts.link(immichId, type) { parts.note(asset, .duplicateLink) }
            case .upload(let type):
                carries(asset)
                let key = AssetRef(entryFile: file, assetId: asset.id).key
                if let immichId = uploaded[key] {
                    parts.note(asset, parts.link(immichId, type) ? .uploaded : .duplicateLink)
                } else {
                    parts.note(asset, inTrash.contains(key) ? .duplicateInTrash : .notInImmich)
                }
            case .attachment:
                carries(asset)
                attach(asset, to: &parts)
            case .content:
                if asset.kind == .multiPinMap || asset.kind == .genericMap {
                    addPlaces(of: asset, to: &parts)
                } else if ExtraText.makesExtra(asset.kind) {
                    if let details = AssetDetails.read(asset, root: exportRoot),
                        let extra = ExtraText.extra(kind: asset.kind, details: details)
                    {
                        parts.extras.append(extra)
                    } else {
                        parts.note(asset, .noDetails)
                    }
                } else {
                    parts.note(asset, .unknownKind)
                }
            case .omit:
                parts.note(asset, .omitted)
            case .undecided:
                carries(asset)
                parts.note(asset, .undecided)
            case .notImported(let reason):
                parts.note(asset, reason)
            }
        }

        let createdAt = earliest ?? evening
        let title = resolved.entry.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let entry = Entry(
            id: ids.entryID(sourceFile: file), day: resolved.day, timeZone: timeZone.identifier,
            createdAt: createdAt, updatedAt: createdAt, title: title?.isEmpty == false ? title : nil, body: body,
            media: parts.media, places: parts.places, attachments: parts.attachments.map(\.ref),
            extras: parts.extras, source: "apple-journal:" + ImportIDs.nfc(file), conflictOf: nil, schemaVersion: 1)
        return BuiltEntry(entry: entry, attachments: parts.attachments, items: parts.items)
    }

    /// The capture date to give Immich for an uploaded asset: its sidecar date, else 12:00 of
    /// `day` in the time zone. (A `day` that is not `yyyy-MM-dd` gives 1970-01-01 12:00 UTC; the
    /// planner never gives one, and `build` throws `badDay` for it first.)
    public func uploadDate(for asset: ExportAsset, day: String) -> Date {
        asset.sidecar?.date ?? localTime(hour: 12, day: day) ?? Date(timeIntervalSince1970: 12 * 3600)
    }

    // MARK: Parts

    /// What the assets of one entry add up to.
    private struct Parts {
        let entryFile: String
        var media: [MediaRef] = []
        var linked: Set<String> = []
        var places: [Place] = []
        var extras: [Extra] = []
        var attachments: [PendingAttachment] = []
        var items: [ReportItem] = []

        init(entryFile: String) { self.entryFile = entryFile }

        /// Links the Immich asset; false when the entry already links it.
        mutating func link(_ immichId: String, _ type: MediaType) -> Bool {
            guard linked.insert(immichId).inserted else { return false }
            media.append(MediaRef(link: .immich(assetId: immichId), type: type))
            return true
        }

        mutating func note(_ asset: ExportAsset, _ reason: ReportReason) {
            items.append(ReportItem(entryFile: entryFile, assetId: asset.id, kind: asset.kind.rawValue, reason: reason))
        }
    }

    /// One place per usable visit, in visit order. A visit within 1e-5 degrees of an earlier place
    /// of the entry with the same name is dropped.
    private func addPlaces(of asset: ExportAsset, to parts: inout Parts) {
        var usable = 0
        for visit in asset.sidecar?.visits ?? [] {
            let lat = visit.latitude
            let lon = visit.longitude
            guard lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180 else {
                parts.note(asset, .badCoordinates)
                continue
            }
            usable += 1
            let placeName = ExtraText.clean(visit.placeName)
            let city = ExtraText.clean(visit.city)
            let name = placeName ?? city ?? "Place"
            let near = parts.places.contains {
                $0.name == name && abs($0.latitude - lat) <= 1e-5 && abs($0.longitude - lon) <= 1e-5
            }
            if near { continue }
            parts.places.append(
                Place(
                    name: name, address: placeName != nil ? city : nil, latitude: lat, longitude: lon,
                    source: .migration))
        }
        if usable == 0 { parts.note(asset, .mapWithoutPlaces) }
    }

    /// An audio file as an attachment with a derived id, unless it is gone or too large once sealed.
    private func attach(_ asset: ExportAsset, to parts: inout Parts) {
        guard let path = asset.file else {
            parts.note(asset, .missingFile)
            return
        }
        let url = exportRoot.appendingPathComponent(path)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            let size = (attributes[.size] as? NSNumber)?.intValue
        else {
            parts.note(asset, .missingFile)
            return
        }
        guard size + Self.sealOverhead <= OpenJournalLimits.maxAttachmentBytes else {
            parts.note(asset, .attachmentTooLarge)
            return
        }
        let ref = AttachmentRef(
            id: ids.attachmentID(entryFile: parts.entryFile, assetId: asset.id), kind: "audio",
            fileName: ImportIDs.nfc(url.lastPathComponent), byteCount: size)
        parts.attachments.append(PendingAttachment(ref: ref, file: url))
    }

    /// `hour`:00 of `day` (`yyyy-MM-dd`) in the time zone; nil when `day` is not a valid date.
    private func localTime(hour: Int, day: String) -> Date? {
        guard (try? DayWindow(day: day)) != nil else { return nil }
        let numbers = day.split(separator: "-").compactMap { Int($0) }
        guard numbers.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: numbers[0], month: numbers[1], day: numbers[2], hour: hour))
    }
}
