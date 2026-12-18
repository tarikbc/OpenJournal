import Foundation

public enum AssetKind: String, Codable, Sendable {
    case photo, livePhoto, video, thirdPartyMedia, audio, music
    case multiPinMap, genericMap, workoutRoute, workoutIcon
    case motionActivity, stateOfMind, contact, link, unknown

    /// Kinds that can be matched to a photo or video in Immich.
    /// `thirdPartyMedia` is matchable only when its file is an image or video;
    /// the matcher checks the file extension.
    public var isMatchable: Bool {
        switch self {
        case .photo, .livePhoto, .video, .thirdPartyMedia: return true
        default: return false
        }
    }
}

public struct Visit: Codable, Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double
    public var city: String?
    public var placeName: String?

    public init(latitude: Double, longitude: Double, city: String? = nil, placeName: String? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.city = city
        self.placeName = placeName
    }
}

/// Resource sidecar JSON. `date` is seconds since 2001-01-01 UTC in the file.
public struct Sidecar: Codable, Sendable, Equatable {
    public var date: Date?
    public var placeName: String?
    public var visits: [Visit]

    public init(date: Date? = nil, placeName: String? = nil, visits: [Visit] = []) {
        self.date = date
        self.placeName = placeName
        self.visits = visits
    }

    private enum CodingKeys: String, CodingKey { case date, placeName, visits }

    /// Every field decodes on its own: one bad field never loses the others.
    /// Throws only when the top level is not a JSON object.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let seconds = try? c.decodeIfPresent(Double.self, forKey: .date) {
            date = Date(timeIntervalSinceReferenceDate: seconds)
        } else {
            date = nil
        }
        placeName = (try? c.decodeIfPresent(String.self, forKey: .placeName)) ?? nil
        let lossy = (try? c.decodeIfPresent([LossyVisit].self, forKey: .visits)) ?? nil
        visits = (lossy ?? []).compactMap(\.visit)
    }

    private struct LossyVisit: Decodable {
        let visit: Visit?
        init(from decoder: Decoder) { visit = try? Visit(from: decoder) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(date?.timeIntervalSinceReferenceDate, forKey: .date)
        try c.encodeIfPresent(placeName, forKey: .placeName)
        try c.encode(visits, forKey: .visits)
    }
}

public struct ExportAsset: Codable, Sendable, Equatable {
    /// The gridItem id (can differ from the file UUID, for example videos).
    public let id: String
    public let kind: AssetKind
    /// Path relative to the export folder, for example `Resources/<UUID>.heic`.
    public let file: String?
    public let sidecar: Sidecar?

    public init(id: String, kind: AssetKind, file: String?, sidecar: Sidecar?) {
        self.id = id
        self.kind = kind
        self.file = file
        self.sidecar = sidecar
    }
}

public struct ExportEntry: Codable, Sendable, Equatable {
    public let sourceFile: String
    /// `yyyy-MM-dd`: the journal date. It is the date in the page header (`div.pageHeader`)
    /// when that parses, otherwise the file name day.
    public let day: String
    /// `yyyy-MM-dd` from the file name (the day the entry was written). Always set.
    public let fileDay: String
    public let title: String?
    public let assets: [ExportAsset]

    public init(
        sourceFile: String, day: String, fileDay: String? = nil, title: String?, assets: [ExportAsset]
    ) {
        self.sourceFile = sourceFile
        self.day = day
        self.fileDay = fileDay ?? day
        self.title = title
        self.assets = assets
    }
}

public struct ParseIssue: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case invalidFileName, invalidHTML, assetWithoutIdOrFile, gridItemOutsideGrid
        case missingMediaFile, nonHTMLFile, badSidecar
        /// A grid item with a file but no id. Kept; `detail` is the file.
        case emptyAssetId
        /// A second asset with the same id in one entry, so the same `(entry file, id)` key.
        /// Kept; `detail` is the id (the file for an empty id). Matching uses the first one.
        case duplicateAssetId
        /// The page has a `pageHeader` whose text is not an English full date. Kept with the
        /// file name day; `detail` is nil.
        case headerDateUnreadable
        /// The header date is more than 2 days from the file name day. Kept with the header
        /// date; `detail` is the file name day.
        case headerDateFar
    }

    public let file: String
    public let kind: Kind
    public let detail: String?

    public init(file: String, kind: Kind, detail: String? = nil) {
        self.file = file
        self.kind = kind
        self.detail = detail
    }
}

public struct ExportParseResult: Sendable {
    /// The folder that holds `Entries/` and `Resources/`. Asset `file` paths are relative to it.
    public let root: URL
    public let entries: [ExportEntry]
    public let issues: [ParseIssue]

    public init(root: URL, entries: [ExportEntry], issues: [ParseIssue]) {
        self.root = root
        self.entries = entries
        self.issues = issues
    }
}

extension ExportEntry {
    private enum CodingKeys: String, CodingKey { case sourceFile, day, fileDay, title, assets }

    /// Older files have no `fileDay`: it falls back to `day`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let day = try c.decode(String.self, forKey: .day)
        self.init(
            sourceFile: try c.decode(String.self, forKey: .sourceFile), day: day,
            fileDay: try c.decodeIfPresent(String.self, forKey: .fileDay),
            title: try c.decodeIfPresent(String.self, forKey: .title),
            assets: try c.decode([ExportAsset].self, forKey: .assets))
    }
}
