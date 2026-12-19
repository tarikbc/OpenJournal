import Foundation

/// The journal as Markdown files, one per entry, for Settings › Export as Markdown.
///
/// Each file starts with a front matter (id, day, time zone, written and changed times in UTC, then the conflict and
/// the source when set), then the title as a heading, the text as written, and the sections Media, Places,
/// Attachments and extras, each only when the entry has one. The extras section is headed "From Apple Journal" for an
/// imported entry (`source` is set) and "Details" for the app's own extras (the Your day card). Media link to Immich
/// (`immichURL`, the away address); nothing is downloaded. Attachments stay encrypted on the server and are only named.
public enum MarkdownExport {
    public struct File: Equatable, Sendable {
        public let name: String
        public let text: String

        public init(name: String, text: String) {
            self.name = name
            self.text = text
        }
    }

    /// One file per entry, by day, then by the time it was written. Two entries never get the same name: when the
    /// short name is taken, the file is named with the entry's whole id.
    public static func files(for entries: [Entry], immichURL: URL?) -> [File] {
        let ordered = entries.sorted { a, b in
            if a.day != b.day { return a.day < b.day }
            if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
            return a.id.uuidString < b.id.uuidString
        }
        var taken = Set<String>()
        return ordered.map { entry in
            var name = fileName(for: entry)
            if taken.contains(name) { name = "\(dayPart(entry))-\(entry.id.uuidString.lowercased()).md" }
            var number = 2
            let base = name.dropLast(3)
            while taken.contains(name) {
                name = "\(base)-\(number).md"
                number += 1
            }
            taken.insert(name)
            return File(name: name, text: markdown(for: entry, immichURL: immichURL))
        }
    }

    /// "2026-12-18-1a2b3c4d.md": the day and the start of the id. A day that is not "yyyy-MM-dd" reads "undated".
    public static func fileName(for entry: Entry) -> String {
        "\(dayPart(entry))-\(entry.id.uuidString.lowercased().prefix(8)).md"
    }

    public static func markdown(for entry: Entry, immichURL: URL?) -> String {
        var blocks = [frontMatter(entry)]
        if let title = entry.title.map(oneLine), !title.isEmpty { blocks.append("# \(title)") }
        let body = trimmingTrailingNewlines(entry.body)
        if !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { blocks.append(body) }
        appendSection("Media", entry.media.map { mediaLine($0, immichURL: immichURL) }, to: &blocks)
        appendSection("Places", entry.places.map(placeLine), to: &blocks)
        appendSection(
            "Attachments",
            entry.attachments.map {
                "- \(oneLine($0.fileName)) (\(oneLine($0.kind)), kept encrypted on the server; not exported)"
            }, to: &blocks)
        appendSection(
            entry.source == nil ? "Details" : "From Apple Journal",
            entry.extras.map { "- \(oneLine($0.kind)): \(oneLine($0.text))" }, to: &blocks)
        return blocks.joined(separator: "\n\n") + "\n"
    }

    // MARK: Parts

    private static func frontMatter(_ entry: Entry) -> String {
        var lines = [
            "---",
            "id: \(entry.id.uuidString.lowercased())",
            "day: \(entry.day)",
            "timeZone: \(entry.timeZone)",
            "created: \(timestamp(entry.createdAt))",
            "updated: \(timestamp(entry.updatedAt))",
        ]
        if let conflictOf = entry.conflictOf { lines.append("conflictOf: \(conflictOf.uuidString.lowercased())") }
        if let source = entry.source { lines.append("source: \(quoted(source))") }
        lines.append("---")
        return lines.joined(separator: "\n")
    }

    private static func appendSection(_ heading: String, _ lines: [String], to blocks: inout [String]) {
        guard !lines.isEmpty else { return }
        blocks.append("## \(heading)")
        blocks.append(lines.joined(separator: "\n"))
    }

    private static func mediaLine(_ media: MediaRef, immichURL: URL?) -> String {
        let kind = switch media.type {
        case .photo: "Photo"
        case .video: "Video"
        case .livePhoto: "Live Photo"
        }
        let item: String
        switch media.link {
        case .immich(let assetId):
            if let immichURL {
                let link = immichURL.appendingPathComponent("photos").appendingPathComponent(assetId)
                item = "[\(kind)](\(link.absoluteString))"
            } else {
                item = "\(kind) (Immich asset \(assetId))"
            }
        case .pending(let photo):
            item = "\(kind) still on the iPhone, not in Immich yet (taken \(timestamp(photo.capturedAt)))"
        }
        guard let caption = media.caption.map(oneLine), !caption.isEmpty else { return "- \(item)" }
        return "- \(item): \(caption)"
    }

    private static func placeLine(_ place: Place) -> String {
        var name = oneLine(place.name)
        if let address = place.address.map(oneLine), !address.isEmpty { name += ", \(address)" }
        return "- \(name) (\(coordinate(place.latitude)), \(coordinate(place.longitude)))"
    }

    // MARK: Text

    private static func dayPart(_ entry: Entry) -> String {
        CalendarDay(entry.day)?.text ?? "undated"
    }

    /// ISO 8601 in UTC, whole seconds: "2026-12-19T01:00:00Z".
    private static func timestamp(_ date: Date) -> String {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down)).formatted(.iso8601)
    }

    /// Up to six decimals, no trailing zeros: "-23.5", "0".
    private static func coordinate(_ value: Double) -> String {
        var text = String(format: "%.6f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text == "-0" ? "0" : text
    }

    /// A YAML double-quoted string: backslashes, quotes and line breaks escaped.
    private static func quoted(_ text: String) -> String {
        var result = "\""
        for character in text.unicodeScalars {
            switch character {
            case "\\": result += "\\\\"
            case "\"": result += "\\\""
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default: result.unicodeScalars.append(character)
            }
        }
        return result + "\""
    }

    /// One line of a list or a heading: line breaks become spaces, and the ends are trimmed.
    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    private static func trimmingTrailingNewlines(_ text: String) -> String {
        var text = Substring(text)
        while let last = text.last, last.isNewline { text.removeLast() }
        return String(text)
    }
}
