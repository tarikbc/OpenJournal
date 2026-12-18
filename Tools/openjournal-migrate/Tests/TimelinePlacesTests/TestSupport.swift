import Foundation
import OpenJournalCore

@testable import TimelinePlaces

func date(_ iso: String) -> Date {
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    if let d = plain.date(from: iso) { return d }
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return fractional.date(from: iso)!
}

/// Temporary files in a fresh folder.
final class TempFiles {
    let folder: URL
    private var count = 0

    init() {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("timeline-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func write(_ text: String) -> URL {
        count += 1
        let url = folder.appendingPathComponent("file-\(count).json")
        try? Data(text.utf8).write(to: url)
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

extension GeoPosition {
    func moved(northMeters m: Double) -> GeoPosition {
        GeoPosition(latitude: latitude + m / 111_195.08, longitude: longitude)
    }
}

/// An entry of the journal: random id, title nil, `createdAt == updatedAt` on a whole second.
func entry(
    day: String, zone: String = "America/Sao_Paulo", places: [Place] = [], body: String = "Entry."
) -> Entry {
    let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    return Entry(
        id: UUID(), day: day, timeZone: zone, createdAt: now, updatedAt: now, title: nil,
        body: body, places: places)
}

/// A kept visit that starts at `startISO` and lasts `minutes`.
func visit(
    _ startISO: String, minutes: Int, at position: GeoPosition, kind: PlaceKind = .other,
    probability: Double = 0.9
) -> TimelineVisit {
    let start = date(startISO)
    return TimelineVisit(
        start: start, end: start.addingTimeInterval(TimeInterval(minutes * 60)),
        position: position, placeID: nil, kind: kind, probability: probability)
}
