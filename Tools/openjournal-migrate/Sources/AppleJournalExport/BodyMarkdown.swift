import Foundation

/// Converts the body of an Apple Journal entry page (`div.bodyText`) to Markdown.
///
/// One source line is one Markdown line: a single newline is a line break (the app renders it
/// so). Bold and italic come from `<b>`/`<strong>`/`<i>`/`<em>` and from the page's CSS class
/// rules (`tag.class` or `.class`) on `span`, `p` and `li`.
public enum BodyMarkdown {
    /// The body as Markdown; "" when the page has no `div.bodyText`.
    /// Throws only when the HTML cannot be parsed.
    public static func markdown(entryHTML: Data) throws -> String {
        let doc = try ExportParser.document(entryHTML)
        let query = "(//div[contains(concat(' ', normalize-space(@class), ' '), ' bodyText ')])[1]"
        guard let body = try doc.nodes(forXPath: query).first as? XMLElement else { return "" }
        let css = try doc.nodes(forXPath: "//style").map { $0.stringValue ?? "" }.joined(separator: "\n")
        var converter = Converter(styles: ClassStyles(css: css))
        converter.block(body, style: InlineStyle())
        return converter.finish()
    }
}

// MARK: - Styles

struct InlineStyle: Equatable {
    var bold = false
    var italic = false
}

/// The bold/italic declarations of the page's CSS rules whose selector is `tag.class` or `.class`.
struct ClassStyles {
    private struct Rule {
        let tag: String?
        let bold: Bool?
        let italic: Bool?
    }

    private var rules: [String: [Rule]] = [:]

    init(css: String) {
        var text = css.replacingOccurrences(of: #"/\*.*?\*/"#, with: " ", options: .regularExpression)
        for marker in ["<!--", "-->", "<![CDATA[", "]]>"] {
            text = text.replacingOccurrences(of: marker, with: " ")
        }
        let selectorPattern = #"^([A-Za-z][A-Za-z0-9]*)?\.([A-Za-z0-9_-]+)$"#
        for chunk in text.split(separator: "}") {
            let parts = chunk.split(separator: "{", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            var bold: Bool?
            var italic: Bool?
            for declaration in parts[1].split(separator: ";") {
                let pair = declaration.split(separator: ":", maxSplits: 1)
                guard pair.count == 2 else { continue }
                let property = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = pair[1].replacingOccurrences(of: "!important", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                switch property {
                case "font-weight": bold = Self.isBold(value) ?? bold
                case "font-style": italic = Self.isItalic(value) ?? italic
                default: break
                }
            }
            if bold == nil && italic == nil { continue }
            for selector in parts[0].split(separator: ",") {
                let s = selector.trimmingCharacters(in: .whitespacesAndNewlines)
                guard s.range(of: selectorPattern, options: .regularExpression) != nil else { continue }
                let dot = s.firstIndex(of: ".")!
                let tag = dot == s.startIndex ? nil : s[..<dot].lowercased()
                let cls = String(s[s.index(after: dot)...])
                rules[cls, default: []].append(Rule(tag: tag, bold: bold, italic: italic))
            }
        }
    }

    /// `bold`, `bolder` or 600–900 (and more) are bold; `normal`, `lighter` and 100–500 are not.
    private static func isBold(_ value: String) -> Bool? {
        switch value {
        case "bold", "bolder": return true
        case "normal", "lighter": return false
        default:
            guard let n = Int(value) else { return nil }
            return n >= 600
        }
    }

    private static func isItalic(_ value: String) -> Bool? {
        if value == "italic" || value.hasPrefix("oblique") { return true }
        if value == "normal" { return false }
        return nil
    }

    /// Applies the `.class` rules, then the more specific `tag.class` rules, each in source order.
    func apply(to style: inout InlineStyle, tag: String, classes: [String]) {
        for specific in [false, true] {
            for cls in classes {
                for rule in rules[cls] ?? [] where (rule.tag != nil) == specific {
                    if specific, rule.tag != tag { continue }
                    if let bold = rule.bold { style.bold = bold }
                    if let italic = rule.italic { style.italic = italic }
                }
            }
        }
    }
}

// MARK: - Converter

private struct Run {
    var text: String
    var style: InlineStyle
    /// Markdown syntax added by the converter (link brackets and targets): never escaped.
    var raw = false
}

private struct Line {
    var text: String
    var inList: Bool
    var quoteDepth: Int
    var isEmpty: Bool { text.isEmpty }
}

private enum Frame {
    case quote
    case list(ordered: Bool, next: Int)
    /// A list item. The marker is taken when the item emits its first text line, so an empty
    /// item takes no number.
    case item(marker: String?, used: Bool)
}

private struct Converter {
    let styles: ClassStyles
    var lines: [Line] = []
    var runs: [Run] = []
    var frames: [Frame] = []

    init(styles: ClassStyles) { self.styles = styles }

    private static let blockTags: Set<String> = [
        "p", "div", "li", "ul", "ol", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "pre",
        "section", "article", "header", "footer", "table", "tr", "dl", "dt", "dd", "hr",
        "figure", "address", "center", "body",
    ]
    private static let skippedTags: Set<String> = ["style", "script", "head", "title", "noscript", "template"]
    private static let styledTags: Set<String> = ["span", "p", "li"]

    // MARK: Walk

    mutating func walk(_ node: XMLNode, style: InlineStyle) {
        switch node.kind {
        case .text:
            runs.append(Run(text: node.stringValue ?? "", style: style))
        case .element:
            guard let element = node as? XMLElement else { return }
            let tag = (element.localName ?? element.name ?? "").lowercased()
            if Self.skippedTags.contains(tag) { return }
            if tag == "br" {
                lineBreak()
            } else if Self.blockTags.contains(tag) {
                block(element, style: style)
            } else if tag == "a", let href = element.attribute(forName: "href")?.stringValue,
                let target = Self.linkTarget(href)
            {
                link(element, target: target, style: childStyle(element, tag: tag, style: style))
            } else {
                children(element, style: childStyle(element, tag: tag, style: style))
            }
        default:
            break
        }
    }

    mutating func block(_ element: XMLElement, style: InlineStyle) {
        let tag = (element.localName ?? element.name ?? "").lowercased()
        let inner = childStyle(element, tag: tag, style: style)
        flush()
        let start = lines.count
        switch tag {
        case "ul", "ol": frames.append(.list(ordered: tag == "ol", next: 1))
        case "li": frames.append(.item(marker: nil, used: false))
        case "blockquote": frames.append(.quote)
        default: break
        }
        children(element, style: inner)
        flush()
        if ["ul", "ol", "li", "blockquote"].contains(tag) { frames.removeLast() }
        // An item without text is dropped, with any empty lines it made.
        if tag == "li", lines[start...].allSatisfy(\.isEmpty) {
            lines.removeSubrange(start...)
        }
    }

    private mutating func children(_ element: XMLElement, style: InlineStyle) {
        for child in element.children ?? [] { walk(child, style: style) }
    }

    private mutating func link(_ element: XMLElement, target: String, style: InlineStyle) {
        let lineCount = lines.count
        let open = runs.count
        runs.append(Run(text: "[", style: style, raw: true))
        children(element, style: style)
        // A link without visible text keeps only its text (spaces); a line break inside it
        // leaves the brackets as they are.
        if lines.count == lineCount, open < runs.count,
            runs[(open + 1)...].allSatisfy({ !$0.raw && Self.isBlank($0.text) })
        {
            runs.remove(at: open)
            return
        }
        runs.append(Run(text: "](\(target))", style: style, raw: true))
    }

    private func childStyle(_ element: XMLElement, tag: String, style: InlineStyle) -> InlineStyle {
        var s = style
        switch tag {
        case "b", "strong": s.bold = true
        case "i", "em": s.italic = true
        default: break
        }
        if Self.styledTags.contains(tag), let cls = element.attribute(forName: "class")?.stringValue {
            styles.apply(to: &s, tag: tag, classes: cls.split(whereSeparator: \.isWhitespace).map(String.init))
        }
        return s
    }

    // MARK: Lines

    /// `br`: ends the current line; on a line without text it is one empty line.
    private mutating func lineBreak() {
        let content = Self.render(runs)
        runs = []
        if content.isEmpty {
            lines.append(Line(text: "", inList: false, quoteDepth: 0))
        } else {
            emit(content)
        }
    }

    /// Ends the current line at a block edge; a line without text makes nothing.
    private mutating func flush() {
        let content = Self.render(runs)
        runs = []
        if !content.isEmpty { emit(content) }
    }

    private mutating func emit(_ content: String) {
        var prefix = ""
        var inList = false
        var quoteDepth = 0
        for i in frames.indices {
            switch frames[i] {
            case .quote:
                prefix += "> "
                quoteDepth += 1
            case .list:
                break
            case .item(let marker, let used):
                inList = true
                let mark = marker ?? takeMarker(below: i)
                prefix += used ? String(repeating: " ", count: mark.count) : mark
                frames[i] = .item(marker: mark, used: true)
            }
        }
        // No lazy continuation: the first line after a list or a quote starts a new block.
        if let last = lines.last, !last.isEmpty,
            (last.inList && !inList) || last.quoteDepth > quoteDepth
        {
            lines.append(Line(text: "", inList: false, quoteDepth: 0))
        }
        lines.append(Line(text: prefix + Self.escapeLineStart(content), inList: inList, quoteDepth: quoteDepth))
    }

    /// The marker of the item at `index`: from the nearest list above it (`- ` when none).
    private mutating func takeMarker(below index: Int) -> String {
        for j in stride(from: index - 1, through: 0, by: -1) {
            if case .list(let ordered, let next) = frames[j] {
                guard ordered else { return "- " }
                frames[j] = .list(ordered: true, next: next + 1)
                return "\(next). "
            }
        }
        return "- "
    }

    mutating func finish() -> String {
        flush()
        var out: [String] = []
        for line in lines {
            if line.isEmpty {
                if out.isEmpty || out.last == "" { continue }
                out.append("")
            } else {
                out.append(line.text)
            }
        }
        while out.last == "" { out.removeLast() }
        return out.joined(separator: "\n")
    }

    // MARK: Inline text

    private static func isHTMLSpace(_ c: Character) -> Bool {
        c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{0C}" || c == "\r\n"
    }

    private static func isBlank(_ text: String) -> Bool {
        text.allSatisfy { isHTMLSpace($0) || $0 == "\u{00A0}" }
    }

    /// The Markdown text of one line (without prefix and line-start escapes): whitespace
    /// collapsed, NBSP as a plain space, the line's edge spaces trimmed, runs of one style
    /// merged, spaces at the edges of a marked run moved outside the marks.
    private static func render(_ runs: [Run]) -> String {
        // 1. Collapse HTML whitespace runs (across runs) to one space; NBSP is a kept space.
        var pieces: [Run] = []
        var lastWasCollapsible = false
        for run in runs {
            if run.raw {
                pieces.append(run)
                lastWasCollapsible = false
                continue
            }
            var text = ""
            for c in run.text {
                if isHTMLSpace(c) {
                    if !lastWasCollapsible { text.append(" ") }
                    lastWasCollapsible = true
                } else {
                    text.append(c == "\u{00A0}" ? " " : c)
                    lastWasCollapsible = false
                }
            }
            if !text.isEmpty { pieces.append(Run(text: text, style: run.style)) }
        }
        // 2. Drop the leading spaces and trim the trailing spaces of the line.
        while let first = pieces.first, !first.raw {
            let kept = String(first.text.drop { $0 == " " })
            if kept.isEmpty { pieces.removeFirst() } else { pieces[0].text = kept; break }
        }
        while let last = pieces.last, !last.raw {
            let kept = String(last.text.reversed().drop { $0 == " " }.reversed())
            if kept.isEmpty { pieces.removeLast() } else { pieces[pieces.count - 1].text = kept; break }
        }
        // 3. Merge adjacent runs of one style.
        var merged: [Run] = []
        for piece in pieces {
            if let last = merged.last, !last.raw, !piece.raw, last.style == piece.style {
                merged[merged.count - 1].text += piece.text
            } else {
                merged.append(piece)
            }
        }
        // 4. Escape and mark.
        var out = ""
        for run in merged {
            if run.raw {
                out += run.text
                continue
            }
            let marks = run.style.bold && run.style.italic ? "***" : run.style.bold ? "**" : run.style.italic ? "*" : ""
            let lead = String(run.text.prefix { $0 == " " })
            let rest = run.text.dropFirst(lead.count)
            let trail = String(rest.reversed().prefix { $0 == " " })
            let core = rest.dropLast(trail.count)
            out += core.isEmpty ? lead : lead + marks + escape(core) + marks + trail
        }
        return out
    }

    private static func escape<S: StringProtocol>(_ text: S) -> String {
        var out = ""
        for c in text {
            if c == "\\" || c == "*" || c == "_" || c == "`" || c == "[" || c == "]" { out.append("\\") }
            out.append(c)
        }
        return out
    }

    /// A backslash before a line start that Markdown would read as a block: `#`, `>`, `+ `,
    /// `- ` (or alone), digits with `. ` or `) ` (or alone), a line of only `-` or `=`, `~~~`.
    static func escapeLineStart(_ line: String) -> String {
        let chars = Array(line)
        guard let first = chars.first else { return line }
        let endsOrSpace: (Int) -> Bool = { $0 >= chars.count || chars[$0] == " " }
        switch first {
        case "#", ">":
            return "\\" + line
        case "+", "-":
            if endsOrSpace(1) { return "\\" + line }
            if first == "-", chars.allSatisfy({ $0 == "-" || $0 == " " }) { return "\\" + line }
        case "=":
            if chars.allSatisfy({ $0 == "=" || $0 == " " }) { return "\\" + line }
        case "~":
            if line.hasPrefix("~~~") { return "\\" + line }
        default:
            var i = 0
            while i < chars.count, chars[i].isASCII, chars[i].isNumber { i += 1 }
            if i > 0, i < chars.count, chars[i] == "." || chars[i] == ")", endsOrSpace(i + 1) {
                return String(chars[..<i]) + "\\" + String(chars[i...])
            }
        }
        return line
    }

    /// The Markdown target of an `http`, `https` or `mailto` link, with `(`, `)`, `[`, `]`,
    /// `\`, spaces and control characters percent-encoded; nil for any other link.
    static func linkTarget(_ href: String) -> String? {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        guard ["http", "https", "mailto"].contains(trimmed[..<colon].lowercased()) else { return nil }
        var out = ""
        for scalar in trimmed.unicodeScalars {
            switch scalar {
            case "(", ")", "[", "]", "\\", " ":
                out += String(format: "%%%02X", scalar.value)
            default:
                if CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains(scalar) {
                    for byte in String(scalar).utf8 { out += String(format: "%%%02X", byte) }
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }
}
