import Foundation

public enum ExportParserError: Error, Equatable {
    case entriesFolderMissing(String)
}

public enum ExportParser {
    private static let weekdays: Set<String> = [
        "Segunda", "Terça", "Quarta", "Quinta", "Sexta", "Sábado", "Domingo",
    ]

    /// Parse every entry in `<root>/Entries`, sorted by day then file name.
    /// The root is `folder`, or a single sub folder of `folder` that has `Entries`.
    /// Throws only when no `Entries` folder exists; all other problems are issues.
    public static func parse(folder: URL) throws -> ExportParseResult {
        let fm = FileManager.default
        let root = try locateRoot(folder)
        let entriesDir = root.appendingPathComponent("Entries", isDirectory: true)
        let names = try fm.contentsOfDirectory(atPath: entriesDir.path).sorted()

        var entries: [ExportEntry] = []
        var issues: [ParseIssue] = []
        for name in names {
            // Hidden files (`.DS_Store` from Finder, `._*` resource forks) are not entries.
            if name.hasPrefix(".") { continue }
            let source = "Entries/\(name)"
            guard name.lowercased().hasSuffix(".html") else {
                issues.append(ParseIssue(file: source, kind: .nonHTMLFile))
                continue
            }
            guard let data = try? Data(contentsOf: entriesDir.appendingPathComponent(name)) else {
                issues.append(ParseIssue(file: source, kind: .invalidHTML, detail: "unreadable"))
                continue
            }
            let result = parseEntry(html: data, fileName: name, sourceFile: source, exportRoot: root)
            if let entry = result.entry { entries.append(entry) }
            issues.append(contentsOf: result.issues)
        }
        entries.sort { ($0.day, $0.sourceFile) < ($1.day, $1.sourceFile) }
        return ExportParseResult(root: root, entries: entries, issues: issues)
    }

    private static func locateRoot(_ folder: URL) throws -> URL {
        let fm = FileManager.default
        func hasEntries(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(
                atPath: url.appendingPathComponent("Entries").path, isDirectory: &isDir) && isDir.boolValue
        }
        if hasEntries(folder) { return folder }
        let subs = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0 != "__MACOSX" && !$0.hasPrefix(".") }
            .map { folder.appendingPathComponent($0, isDirectory: true) }
            .filter(hasEntries)
        if subs.count == 1 { return subs[0] }
        throw ExportParserError.entriesFolderMissing(folder.appendingPathComponent("Entries").path)
    }

    /// Parse one entry. When `exportRoot` is nil, sidecars and media files are not checked.
    /// `entry` is nil when the file name has no valid day or the HTML cannot be parsed.
    static func parseEntry(
        html: Data, fileName: String, sourceFile: String, exportRoot: URL?
    ) -> (entry: ExportEntry?, issues: [ParseIssue]) {
        guard let (fileDay, titleFromName) = parseFileName(fileName) else {
            return (nil, [ParseIssue(file: sourceFile, kind: .invalidFileName)])
        }
        let doc: XMLDocument
        do {
            doc = try document(html)
        } catch {
            return (nil, [ParseIssue(file: sourceFile, kind: .invalidHTML, detail: "\(error)")])
        }

        var issues: [ParseIssue] = []
        var day = fileDay
        var title = titleFromName
        var assets: [ExportAsset] = []
        do {
            let htmlTitle = (try doc.nodes(forXPath: "//div[\(hasClass("title"))]").first?.stringValue ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !htmlTitle.isEmpty { title = htmlTitle }

            if let header = try doc.nodes(forXPath: "//div[\(hasClass("pageHeader"))]").first {
                let text = (header.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let headerDay = parseHeaderDate(text) {
                    day = headerDay
                    if let a = dayFormatter.date(from: headerDay), let b = dayFormatter.date(from: fileDay),
                        abs(a.timeIntervalSince(b)) > 2 * 86_400 + 1
                    {
                        issues.append(ParseIssue(file: sourceFile, kind: .headerDateFar, detail: fileDay))
                    }
                } else {
                    issues.append(ParseIssue(file: sourceFile, kind: .headerDateUnreadable))
                }
            }

            let item = hasClass("gridItem")
            let grid = hasClass("assetGrid")
            // An assetGrid without gridItems is one asset only when it carries an
            // assetType_ class or an image; empty grids (entries without media) are ignored.
            let bareGrid = "\(grid) and not(.//div[\(item)]) and (contains(@class, 'assetType_') or .//img[@src])"
            let query = "//div[\(item) or (\(bareGrid))]"
            for case let node as XMLElement in try doc.nodes(forXPath: query) {
                let cls = node.attribute(forName: "class")?.stringValue ?? ""
                let isItem = cls.split(whereSeparator: \.isWhitespace).contains("gridItem")
                if isItem, try node.nodes(forXPath: "ancestor::div[\(grid)]").isEmpty {
                    issues.append(ParseIssue(file: sourceFile, kind: .gridItemOutsideGrid))
                }
                if let asset = try makeAsset(node, sourceFile: sourceFile, exportRoot: exportRoot, issues: &issues) {
                    assets.append(asset)
                }
            }
            // An asset is known by (entry file, id): report what breaks that key.
            var ids = Set<String>()
            for asset in assets {
                if asset.id.isEmpty {
                    issues.append(ParseIssue(file: sourceFile, kind: .emptyAssetId, detail: asset.file))
                }
                if !ids.insert(asset.id).inserted {
                    issues.append(
                        ParseIssue(
                            file: sourceFile, kind: .duplicateAssetId,
                            detail: asset.id.isEmpty ? asset.file : asset.id))
                }
            }
        } catch {
            issues.append(ParseIssue(file: sourceFile, kind: .invalidHTML, detail: "\(error)"))
            return (nil, issues)
        }
        return (ExportEntry(sourceFile: sourceFile, day: day, fileDay: fileDay, title: title, assets: assets), issues)
    }

    /// The tidy tree of an entry page: the DOCTYPE stripped and the media tags rewritten
    /// (`normalizeHTML`), then parsed with libxml's tidy, external entities never loaded.
    static func document(_ html: Data) throws -> XMLDocument {
        try XMLDocument(
            data: normalizeHTML(html),
            options: [.documentTidyHTML, .nodeLoadExternalEntitiesNever])
    }

    // MARK: - Helpers

    /// Strip any DOCTYPE (no entity declarations reach the parser), then rewrite the
    /// HTML5 media tags that libxml's tidy drops: `<source>` becomes
    /// `<img class="oj_media">`, a `src` on `<video>`/`<audio>` moves to a child
    /// `<img class="oj_media">`, and the container becomes a `<div>`.
    private static func normalizeHTML(_ data: Data) -> Data {
        var text = String(decoding: data, as: UTF8.self)
        let opts: NSString.CompareOptions = [.regularExpression, .caseInsensitive]
        let srcValue = #"("[^"]*"|'[^']*'|[^\s>"']+)"#
        text = text.replacingOccurrences(
            of: #"<!DOCTYPE[^>\[]*(\[[^\]]*\])?\s*>"#, with: "", options: opts)
        text = text.replacingOccurrences(
            of: #"<source\b[^>]*?(?<![\w-])src\s*=\s*"# + srcValue + #"[^>]*>"#,
            with: #"<img class="oj_media" src=$1>"#, options: opts)
        text = text.replacingOccurrences(
            of: #"<(?:video|audio)\b([^>]*?)(?<![\w-])src\s*=\s*"# + srcValue + #"([^>]*)>"#,
            with: #"<div $1 $3><img class="oj_media" src=$2>"#, options: opts)
        text = text.replacingOccurrences(of: #"<(/?)(?:video|audio)\b"#, with: "<$1div", options: opts)
        return Data(text.utf8)
    }

    private static func hasClass(_ name: String) -> String {
        "contains(concat(' ', normalize-space(@class), ' '), ' \(name) ')"
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let headerFormatters: [DateFormatter] = ["EEEE, d MMMM yyyy", "EEEE, MMMM d, yyyy"].map {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.isLenient = false
        f.dateFormat = $0
        return f
    }

    /// `yyyy-MM-dd` for a header such as `Friday, 20 June 2025`; nil when it is not a full English date.
    private static func parseHeaderDate(_ text: String) -> String? {
        let clean = text.replacingOccurrences(of: "\u{00A0}", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for f in headerFormatters {
            if let d = f.date(from: clean) { return dayFormatter.string(from: d) }
        }
        return nil
    }

    /// Day and, for titled entries, the title from the file name. Nil when the day is invalid.
    private static func parseFileName(_ fileName: String) -> (day: String, title: String?)? {
        var base = fileName
        if base.lowercased().hasSuffix(".html") { base.removeLast(5) }
        guard base.range(of: #"^\d{4}-\d{2}-\d{2}(_|$)"#, options: .regularExpression) != nil else {
            return nil
        }
        let day = String(base.prefix(10))
        guard let date = dayFormatter.date(from: day), dayFormatter.string(from: date) == day else {
            return nil
        }
        var rest = String(base.dropFirst(10))
        if rest.hasPrefix("_") { rest.removeFirst() }
        let normalized = rest.precomposedStringWithCanonicalMapping
        if normalized.isEmpty || weekdays.contains(normalized) { return (day, nil) }
        // Duplicate suffix such as `_(1)` carries no title.
        if rest.hasPrefix("("), rest.hasSuffix(")") { return (day, nil) }
        let title = rest.replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return (day, title.isEmpty ? nil : title)
    }

    private static func kind(for classAttr: String) -> AssetKind {
        let token = classAttr.split(whereSeparator: \.isWhitespace).first { $0.hasPrefix("assetType_") }
        guard let token else { return .unknown }
        return AssetKind(rawValue: String(token.dropFirst("assetType_".count))) ?? .unknown
    }

    private static func makeAsset(
        _ item: XMLElement, sourceFile: String, exportRoot: URL?, issues: inout [ParseIssue]
    ) throws -> ExportAsset? {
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

        var file: String?
        if !src.isEmpty {
            let decoded = src.removingPercentEncoding ?? src
            let name = (decoded as NSString).lastPathComponent
            if !name.isEmpty { file = "Resources/\(name)" }
        }
        if id.isEmpty && file == nil {
            issues.append(ParseIssue(file: sourceFile, kind: .assetWithoutIdOrFile))
            return nil
        }
        var sidecar: Sidecar?
        if let exportRoot {
            if let file,
                !FileManager.default.fileExists(atPath: exportRoot.appendingPathComponent(file).path)
            {
                issues.append(ParseIssue(file: sourceFile, kind: .missingMediaFile, detail: file))
            }
            sidecar = readSidecar(id: id, file: file, root: exportRoot, sourceFile: sourceFile, issues: &issues)
        }
        return ExportAsset(id: id, kind: kind, file: file, sidecar: sidecar)
    }

    /// Tries `<id>.json`, then `<file base name>.json`. A candidate that exists but does not
    /// decode falls through to the next one; `badSidecar` is reported only if none decodes.
    private static func readSidecar(
        id: String, file: String?, root: URL, sourceFile: String, issues: inout [ParseIssue]
    ) -> Sidecar? {
        let found = lookupSidecar(id: id, file: file, root: root) {
            try? JSONDecoder().decode(Sidecar.self, from: $0)
        }
        if found.value == nil, let failed = found.failed {
            issues.append(ParseIssue(file: sourceFile, kind: .badSidecar, detail: failed))
        }
        return found.value
    }

    /// The sidecar lookup shared by every reader of `Resources/*.json`. Candidates in order:
    /// `Resources/<id>.json` (the id cut to its last path component, so it cannot leave
    /// `Resources`), then `Resources/<file base name>.json`. Returns the first candidate that
    /// `decode` accepts; `failed` is the first candidate that exists but did not decode.
    static func lookupSidecar<T>(
        id: String, file: String?, root: URL, decode: (Data) -> T?
    ) -> (value: T?, failed: String?) {
        var candidates: [String] = []
        let cleanId = (id as NSString).lastPathComponent
        if !cleanId.isEmpty { candidates.append(cleanId) }
        if let file {
            let base = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
            if !base.isEmpty, !candidates.contains(base) { candidates.append(base) }
        }
        var failed: String?
        for name in candidates {
            let path = "Resources/\(name).json"
            guard let data = try? Data(contentsOf: root.appendingPathComponent(path)) else { continue }
            if let value = decode(data) { return (value, failed) }
            failed = failed ?? path
        }
        return (nil, failed)
    }
}
