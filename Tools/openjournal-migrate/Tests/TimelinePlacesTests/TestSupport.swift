import Foundation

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
