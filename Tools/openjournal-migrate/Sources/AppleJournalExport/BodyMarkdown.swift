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
        // `(?s)`: a comment can span lines.
        var text = css.replacingOccurrences(of: #"(?s)/\*.*?\*/"#, with: " ", options: .regularExpression)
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
    /// Text inside a link's brackets.
    var inLink = false
}

/// One character of a line's content. `user` characters are entry text and may need a
/// backslash; the others are Markdown syntax that the converter added.
struct Piece: Equatable {
    var char: Character
    var user: Bool
    var inLink = false
}

private struct Line {
    /// Quote and list markers of the source structure.
    var prefix: String
    var pieces: [Piece]
    var inList: Bool
    var quoteDepth: Int
    var isEmpty: Bool { pieces.isEmpty }

    static let empty = Line(prefix: "", pieces: [], inList: false, quoteDepth: 0)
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
    var inLink = false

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
            runs.append(Run(text: node.stringValue ?? "", style: style, inLink: inLink))
        case .element:
            guard let element = node as? XMLElement else { return }
            let tag = (element.localName ?? element.name ?? "").lowercased()
            if Self.skippedTags.contains(tag) { return }
            if tag == "br" {
                lineBreak()
            } else if Self.blockTags.contains(tag) {
                block(element, style: style)
            } else if tag == "a", !inLink, let href = element.attribute(forName: "href")?.stringValue,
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
        inLink = true
        children(element, style: style)
        inLink = false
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
            lines.append(.empty)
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

    private mutating func emit(_ content: [Piece]) {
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
        // A line the user typed as "- text" is a list item too.
        if MarkdownEscaper.isTypedListItem(String(content.map(\.char))) { inList = true }
        // No lazy continuation: the first line after a list or a quote starts a new block.
        if let last = lines.last, !last.isEmpty,
            (last.inList && !inList) || last.quoteDepth > quoteDepth
        {
            lines.append(.empty)
        }
        lines.append(Line(prefix: prefix, pieces: content, inList: inList, quoteDepth: quoteDepth))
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
        let contents = MarkdownEscaper.escape(lines.map(\.pieces))
        var out: [String] = []
        for (line, content) in zip(lines, contents) {
            if line.isEmpty {
                if out.isEmpty || out.last == "" { continue }
                out.append("")
            } else {
                out.append(line.prefix + MarkdownEscaper.escapeLineStart(content))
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

    /// The content of one line, before escapes: whitespace collapsed, NBSP as a plain space,
    /// the line's edge spaces trimmed, runs of one style merged, spaces at the edges of a
    /// marked run moved outside the marks.
    private static func render(_ runs: [Run]) -> [Piece] {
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
            if !text.isEmpty { pieces.append(Run(text: text, style: run.style, inLink: run.inLink)) }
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
            if let last = merged.last, !last.raw, !piece.raw, last.style == piece.style, last.inLink == piece.inLink {
                merged[merged.count - 1].text += piece.text
            } else {
                merged.append(piece)
            }
        }
        // 4. Mark.
        var out: [Piece] = []
        func syntax(_ text: String) { out += text.map { Piece(char: $0, user: false) } }
        func user<S: StringProtocol>(_ text: S, inLink: Bool) { out += text.map { Piece(char: $0, user: true, inLink: inLink) } }
        for run in merged {
            if run.raw {
                syntax(run.text)
                continue
            }
            let marks = run.style.bold && run.style.italic ? "***" : run.style.bold ? "**" : run.style.italic ? "*" : ""
            let lead = run.text.prefix { $0 == " " }
            let rest = run.text.dropFirst(lead.count)
            let trail = String(rest.reversed().prefix { $0 == " " })
            let core = rest.dropLast(trail.count)
            user(lead, inLink: run.inLink)
            if core.isEmpty { continue }
            syntax(marks)
            user(core, inLink: run.inLink)
            syntax(marks)
            user(trail, inLink: run.inLink)
        }
        return out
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

// MARK: - Escapes

/// Backslashes only where a Markdown reader would change or hide text the user typed.
/// The entry text is plain text, so every other character stays as typed (the app's editor
/// shows the raw body, where a backslash is noise). A line the user typed as `- text` stays a
/// list item.
enum MarkdownEscaper {
    /// Escapes the user characters of every line. The emphasis and code checks look at the
    /// whole entry: a pair can span lines.
    static func escape(_ lines: [[Piece]]) -> [String] {
        let marked = pairedDelimiters(lines)
        return lines.enumerated().map { lineIndex, pieces in
            var out = ""
            for (i, piece) in pieces.enumerated() {
                let next: Character? = i + 1 < pieces.count ? pieces[i + 1].char : nil
                if piece.user, needsEscape(pieces, at: i, next: next, marked: marked.contains([lineIndex, i])) {
                    out.append("\\")
                }
                out.append(piece.char)
            }
            return out
        }
    }

    private static func needsEscape(_ pieces: [Piece], at i: Int, next: Character?, marked: Bool) -> Bool {
        switch pieces[i].char {
        case "*", "_", "~", "`":
            return marked
        case "\\":
            // An escape or, at the end of a line, a hard line break.
            return next.map(isASCIIPunctuation) ?? true
        case "[":
            return pieces[i].inLink
        case "]":
            // A link `[a](b)`, a reference `[a][b]` or a definition `[a]: b`.
            return pieces[i].inLink || next == "(" || next == "[" || next == ":"
        case "<":
            // An HTML tag, a comment or an autolink.
            guard let next else { return false }
            return (next.isASCII && next.isLetter) || next == "/" || next == "!" || next == "?"
        case "&":
            // An entity or numeric character reference.
            let rest = String(pieces[(i + 1)...].prefix(40).map(\.char))
            return rest.range(of: #"^(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[A-Za-z][A-Za-z0-9]{0,31});"#, options: .regularExpression) != nil
        case "!":
            // An image: `!` right before a link the converter added.
            return i + 1 < pieces.count && !pieces[i + 1].user && pieces[i + 1].char == "["
        default:
            return false
        }
    }

    /// Positions `[line, index]` of user `*`, `_`, `~` and backtick characters that could pair.
    /// - `*`, `_`, `~`: a run that can open or close emphasis (or strikethrough) by the
    ///   CommonMark flanking rules, when the entry has an opener before a closer of the same
    ///   character (any converter `*` mark counts as a pair). A run next to a converter `*`
    ///   mark is always escaped (it would join the mark).
    /// - Backticks: every run whose length occurs twice or more (a code span).
    private static func pairedDelimiters(_ lines: [[Piece]]) -> Set<[Int]> {
        struct DelimiterRun {
            let line: Int
            let range: Range<Int>
            let canOpen: Bool
            let canClose: Bool
            let forced: Bool
        }
        var result = Set<[Int]>()
        for c in ["*", "_", "~"] as [Character] {
            var found: [DelimiterRun] = []
            var syntaxMark = false
            for (l, pieces) in lines.enumerated() {
                var i = 0
                while i < pieces.count {
                    guard pieces[i].char == c else { i += 1; continue }
                    guard pieces[i].user else { syntaxMark = true; i += 1; continue }
                    var j = i
                    while j < pieces.count, pieces[j].char == c, pieces[j].user { j += 1 }
                    let before: Character? = i > 0 ? pieces[i - 1].char : nil
                    let after: Character? = j < pieces.count ? pieces[j].char : nil
                    let forced = (i > 0 && !pieces[i - 1].user && before == c) || (j < pieces.count && !pieces[j].user && after == c)
                    let left = isLeftFlanking(before: before, after: after)
                    let right = isLeftFlanking(before: after, after: before)
                    let canOpen = c == "_" ? left && (!right || isPunctuation(before)) : left
                    let canClose = c == "_" ? right && (!left || isPunctuation(after)) : right
                    found.append(DelimiterRun(line: l, range: i..<j, canOpen: canOpen, canClose: canClose, forced: forced))
                    i = j
                }
            }
            var openerSeen = false
            var paired = syntaxMark
            for run in found {
                if openerSeen && run.canClose { paired = true }
                if run.canOpen { openerSeen = true }
            }
            for run in found where run.forced || (paired && (run.canOpen || run.canClose)) {
                for k in run.range { result.insert([run.line, k]) }
            }
        }
        var ticks: [Int: [(line: Int, range: Range<Int>)]] = [:]
        for (l, pieces) in lines.enumerated() {
            var i = 0
            while i < pieces.count {
                guard pieces[i].char == "`", pieces[i].user else { i += 1; continue }
                var j = i
                while j < pieces.count, pieces[j].char == "`", pieces[j].user { j += 1 }
                ticks[j - i, default: []].append((l, i..<j))
                i = j
            }
        }
        for runs in ticks.values where runs.count >= 2 {
            for run in runs { for k in run.range { result.insert([run.line, k]) } }
        }
        return result
    }

    /// CommonMark left-flanking for a delimiter run between `before` and `after` (nil = the
    /// line edge, which counts as whitespace). Right-flanking is the same test mirrored.
    private static func isLeftFlanking(before: Character?, after: Character?) -> Bool {
        guard let after, !after.isWhitespace else { return false }
        return !isPunctuation(after) || before == nil || before!.isWhitespace || isPunctuation(before)
    }

    private static func isPunctuation(_ c: Character?) -> Bool {
        guard let c else { return false }
        if isASCIIPunctuation(c) { return true }
        guard let scalar = c.unicodeScalars.first else { return false }
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
            .initialPunctuation, .finalPunctuation, .otherPunctuation, .mathSymbol,
            .currencySymbol, .modifierSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }

    private static func isASCIIPunctuation(_ c: Character) -> Bool {
        c.isASCII && "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~".contains(c)
    }

    /// True for a line the user typed as a list item, `- text` (not a thematic break such as
    /// `- - -`).
    static func isTypedListItem(_ line: String) -> Bool {
        line.hasPrefix("- ") && !isDashRule(line)
    }

    /// A line of only `-` and spaces that starts with `-`: a thematic break or a setext
    /// heading underline (or an empty list item).
    private static func isDashRule(_ line: String) -> Bool {
        line.first == "-" && line.allSatisfy { $0 == "-" || $0 == " " }
    }

    /// A backslash before a line start that Markdown would read as structure the user did not
    /// type. A typed `- text` stays a list item; its text gets the same check.
    static func escapeLineStart(_ line: String) -> String {
        func matches(_ pattern: String) -> Bool { line.range(of: pattern, options: .regularExpression) != nil }
        // A setext underline or a thematic break would turn the line above into a heading or
        // hide this line.
        if isDashRule(line) || matches(#"^=+ *$"#) || matches(#"^([*_])( *\1){2,} *$"#) {
            return "\\" + line
        }
        if isTypedListItem(line) {
            return "- " + escapeLineStart(String(line.dropFirst(2)))
        }
        if matches(#"^#{1,6}( |$)"#)  // heading
            || matches(#"^>"#)  // quote
            || matches(#"^[+*]( |$)"#)  // list item with a marker other than "-"
            || matches(#"^(```|~~~)"#)  // code fence
            || matches(#"^\[[ xX]\]( |$)"#)  // task list box
            || (matches(#"^[|:\- ]+$"#) && line.contains("|") && line.contains("-"))  // table rule
        {
            return "\\" + line
        }
        // An ordered list item: `1\. text`.
        if let marker = line.range(of: #"^[0-9]{1,9}[.)]( |$)"#, options: .regularExpression) {
            let digits = line[marker].prefix { $0.isASCII && $0.isNumber }
            return digits + "\\" + line.dropFirst(digits.count)
        }
        return line
    }
}
