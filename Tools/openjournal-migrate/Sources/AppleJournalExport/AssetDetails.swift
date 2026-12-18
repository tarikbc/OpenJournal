import Foundation

/// The fields of a non-media sidecar (`Resources/<id>.json`): workout, group workout, motion
/// activity, music, contact and state of mind. Every field is optional and decodes on its own,
/// so one bad field never loses the others.
public struct AssetDetails: Decodable, Equatable, Sendable {
    public var type, distance, activityType, localizedActivityName, steps, song, artistName,
        albumName, name, labels, associations: String?
    public var duration, totalGroupWorkoutDuration: Double?
    public var numberOfWorkouts: Int?

    public init(
        type: String? = nil, distance: String? = nil, activityType: String? = nil,
        localizedActivityName: String? = nil, steps: String? = nil, song: String? = nil,
        artistName: String? = nil, albumName: String? = nil, name: String? = nil,
        labels: String? = nil, associations: String? = nil, duration: Double? = nil,
        totalGroupWorkoutDuration: Double? = nil, numberOfWorkouts: Int? = nil
    ) {
        self.type = type
        self.distance = distance
        self.activityType = activityType
        self.localizedActivityName = localizedActivityName
        self.steps = steps
        self.song = song
        self.artistName = artistName
        self.albumName = albumName
        self.name = name
        self.labels = labels
        self.associations = associations
        self.duration = duration
        self.totalGroupWorkoutDuration = totalGroupWorkoutDuration
        self.numberOfWorkouts = numberOfWorkouts
    }

    private enum CodingKeys: String, CodingKey {
        case type, distance, activityType, localizedActivityName, steps, song, artistName
        case albumName, name, labels, associations, duration, totalGroupWorkoutDuration
        case numberOfWorkouts
    }

    /// Throws only when the top level is not a JSON object.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String? { (try? c.decodeIfPresent(String.self, forKey: key)) ?? nil }
        func number(_ key: CodingKeys) -> Double? { (try? c.decodeIfPresent(Double.self, forKey: key)) ?? nil }
        type = text(.type)
        distance = text(.distance)
        activityType = text(.activityType)
        localizedActivityName = text(.localizedActivityName)
        song = text(.song)
        artistName = text(.artistName)
        albumName = text(.albumName)
        name = text(.name)
        labels = text(.labels)
        associations = text(.associations)
        duration = number(.duration)
        totalGroupWorkoutDuration = number(.totalGroupWorkoutDuration)
        if let n = number(.numberOfWorkouts), n.rounded() == n, abs(n) < 1e15 {
            numberOfWorkouts = Int(n)
        } else {
            numberOfWorkouts = nil
        }
        // Steps: a number, or text. A whole number in either form gets the fixed "," grouping.
        if let n = number(.steps) {
            steps = Self.numberText(n)
        } else if let s = text(.steps) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.utf8.count <= 15, trimmed.allSatisfy(\.isASCIIDigit), let n = Double(trimmed) {
                steps = Self.numberText(n)
            } else {
                steps = trimmed
            }
        } else {
            steps = nil
        }
    }

    /// Reads the asset's sidecar with the parser's own lookup: `Resources/<asset id>.json`,
    /// then `Resources/<file base name>.json`. Nil when none decodes to a JSON object.
    public static func read(_ asset: ExportAsset, root: URL) -> AssetDetails? {
        ExportParser.lookupSidecar(id: asset.id, file: asset.file, root: root) {
            try? JSONDecoder().decode(AssetDetails.self, from: $0)
        }.value
    }

    /// A number as text with a fixed "," grouping separator and "." decimal separator
    /// (en_US_POSIX rules, whatever the Mac's locale): `5120` → `5,120`. At most 3 decimals.
    public static func numberText(_ value: Double) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","
        f.groupingSize = 3
        f.decimalSeparator = "."
        f.minimumFractionDigits = 0
        f.maximumFractionDigits = 3
        return f.string(from: NSNumber(value: value)) ?? String(value)
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { isASCII && isNumber }
}
