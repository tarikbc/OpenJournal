import Foundation

public enum ExportParserError: Error, Equatable {
    case entriesFolderMissing(String)
    case invalidHTML(String)
}

public enum ExportParser {
    private static let weekdays: Set<String> = [
        "Segunda", "Terça", "Quarta", "Quinta", "Sexta", "Sábado", "Domingo",
    ]

    /// Parse every entry in `<folder>/Entries`, sorted by day then file name.
    public static func parse(folder: URL) throws -> [ExportEntry] {
        let fm = FileManager.default
        let entriesDir = folder.appendingPathComponent("Entries", isDirectory: true)
        guard fm.fileExists(atPath: entriesDir.path) else {
            throw ExportParserError.entriesFolderMissing(entriesDir.path)
        }
        let names = try fm.contentsOfDirectory(atPath: entriesDir.path)
            .filter { $0.lowercased().hasSuffix(".html") && !$0.hasPrefix("._") }
            .sorted()
        var entries: [ExportEntry] = []
        for name in names {
            let data = try Data(contentsOf: entriesDir.appendingPathComponent(name))
            entries.append(
                try parseEntry(
                    html: data, fileName: name, sourceFile: "Entries/\(name)", exportFolder: folder))
        }
        return entries.sorted { ($0.day, $0.sourceFile) < ($1.day, $1.sourceFile) }
    }

    /// Parse one entry. When `exportFolder` is nil, sidecars are not read.
    static func parseEntry(
        html: Data, fileName: String, sourceFile: String, exportFolder: URL?
    ) throws -> ExportEntry {
        let (day, titleFromName) = parseFileName(fileName)
        let doc: XMLDocument
        do {
            doc = try XMLDocument(data: normalizeMediaTags(html), options: [.documentTidyHTML])
        } catch {
            throw ExportParserError.invalidHTML(sourceFile)
        }

        let htmlTitle = try (doc.nodes(forXPath: "//div[\(hasClass("title"))]").first?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = htmlTitle.isEmpty ? titleFromName : htmlTitle

        var assets: [ExportAsset] = []
        for grid in try doc.nodes(forXPath: "//div[\(hasClass("assetGrid"))]") {
            guard let grid = grid as? XMLElement else { continue }
            let items = try grid.nodes(forXPath: ".//div[\(hasClass("gridItem"))]")
            if items.isEmpty {
                // Apple omits the gridItem wrapper for a single asset.
                if let asset = try makeAsset(grid, exportFolder: exportFolder) { assets.append(asset) }
            } else {
                for case let item as XMLElement in items {
                    if let asset = try makeAsset(item, exportFolder: exportFolder) { assets.append(asset) }
                }
            }
        }
        return ExportEntry(sourceFile: sourceFile, day: day, title: title, assets: assets)
    }

    // MARK: - Helpers

    /// libxml's HTML tidy drops HTML5 `<video>`, `<audio>` and `<source>` elements.
    /// Rewrite them so their `src` survives: `<source>` becomes `<img class="oj_media">`,
    /// a `src` on `<video>`/`<audio>` moves to a child `<img class="oj_media">`, and the
    /// container becomes a `<div>`.
    private static func normalizeMediaTags(_ data: Data) -> Data {
        var text = String(decoding: data, as: UTF8.self)
        let opts: NSString.CompareOptions = [.regularExpression, .caseInsensitive]
        text = text.replacingOccurrences(
            of: #"<source\b[^>]*?\bsrc=("[^"]*"|'[^']*')[^>]*>"#,
            with: #"<img class="oj_media" src=$1>"#, options: opts)
        text = text.replacingOccurrences(
            of: #"<(?:video|audio)\b([^>]*?)\bsrc=("[^"]*"|'[^']*')([^>]*)>"#,
            with: #"<div $1 $3><img class="oj_media" src=$2>"#, options: opts)
        text = text.replacingOccurrences(of: #"<(/?)(?:video|audio)\b"#, with: "<$1div", options: opts)
        return Data(text.utf8)
    }

    private static func hasClass(_ name: String) -> String {
        "contains(concat(' ', normalize-space(@class), ' '), ' \(name) ')"
    }

    /// Returns the day and, for titled entries, the title derived from the file name.
    private static func parseFileName(_ fileName: String) -> (day: String, title: String?) {
        var base = fileName
        if base.lowercased().hasSuffix(".html") { base.removeLast(5) }
        guard base.count >= 10 else { return ("", nil) }
        let day = String(base.prefix(10))
        var rest = String(base.dropFirst(10))
        if rest.hasPrefix("_") { rest.removeFirst() }
        if rest.isEmpty || weekdays.contains(rest) { return (day, nil) }
        // Duplicate suffix such as `_(1)` carries no title.
        if rest.hasPrefix("("), rest.hasSuffix(")") { return (day, nil) }
        let title = rest.replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return (day, title.isEmpty ? nil : title)
    }

    private static func kind(for classAttr: String) -> AssetKind {
        let token = classAttr.split(whereSeparator: { $0.isWhitespace })
            .first { $0.hasPrefix("assetType_") }
        guard let token else { return .unknown }
        return AssetKind(rawValue: String(token.dropFirst("assetType_".count))) ?? .unknown
    }

    private static func makeAsset(_ item: XMLElement, exportFolder: URL?) throws -> ExportAsset? {
        let id = item.attribute(forName: "id")?.stringValue ?? ""
        let kind = kind(for: item.attribute(forName: "class")?.stringValue ?? "")

        // Prefer img.asset_image: music items carry other icon <img> tags first.
        let srcQueries = [
            ".//img[\(hasClass("asset_image"))]/@src",
            ".//img[\(hasClass("oj_media"))]/@src", ".//img/@src",
        ]
        var src = ""
        for q in srcQueries {
            if let v = try item.nodes(forXPath: q).first?.stringValue, !v.isEmpty {
                src = v
                break
            }
        }
        if id.isEmpty && src.isEmpty { return nil }

        var file: String?
        if !src.isEmpty {
            var s = src
            if s.hasPrefix("../") { s.removeFirst(3) }
            file = s.removingPercentEncoding ?? s
        }
        let sidecar = exportFolder.flatMap { readSidecar(id: id, file: file, folder: $0) }
        return ExportAsset(id: id, kind: kind, file: file, sidecar: sidecar)
    }

    private static func readSidecar(id: String, file: String?, folder: URL) -> Sidecar? {
        var candidates: [String] = []
        if !id.isEmpty { candidates.append(id) }
        if let file {
            let base = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
            if !base.isEmpty, !candidates.contains(base) { candidates.append(base) }
        }
        for name in candidates {
            let url = folder.appendingPathComponent("Resources/\(name).json")
            guard let data = try? Data(contentsOf: url) else { continue }
            return try? JSONDecoder().decode(Sidecar.self, from: data)
        }
        return nil
    }
}
