import Foundation
import OpenJournalCore

/// Bold and italic of a part of a line in the editor.
struct RichStyle: OptionSet, Hashable, Sendable {
    let rawValue: Int
    static let bold = RichStyle(rawValue: 1)
    static let italic = RichStyle(rawValue: 2)
}

/// A part of a line with one style.
struct RichRun: Equatable, Sendable {
    var text: String
    var style: RichStyle

    init(_ text: String, _ style: RichStyle = []) {
        self.text = text
        self.style = style
    }
}

/// One line of the editor's text: a bullet or a normal line, and its parts.
struct RichLine: Equatable, Sendable {
    var isBullet: Bool
    var runs: [RichRun]

    var text: String { runs.map(\.text).joined() }
}

/// The editor's text model and the Markdown subset of `Entry.body`: bullet lines (`- ` written; `* ` and `+ ` read, at
/// the start of a line), `**bold**`, `*italic*` and `***both***`. A line ends at each "\n", as in the text view. A line
/// that starts with "• " or "– " is text (a typed bullet, or a dialogue dash in Portuguese): an edit never rewrites it.
///
/// Markdown → lines → Markdown gives the same text for every input (bullets come back as `- `), because a line keeps
/// every character it does not read as a mark: other Markdown (`_`, `#`, links, code, nested emphasis, an escaped
/// `\*`, a lone `*`) stays as literal text. Emphasis is read without nesting: a run of 1, 2 or 3 stars opens (by the
/// CommonMark flanking rules for `*`) and the next run that can close it takes the same number of stars; a closing run
/// with more stars may open the next style right away (`**a***b*`).
enum RichMarkdown {
    /// The list markers read as bullets: what the editor writes, and the other Markdown list markers.
    static let readMarkers = ["- ", "* ", "+ "]
    /// Typed list markers that stay text, but that the List style takes off (as the raw Markdown editor did).
    static let literalListMarkers = ["• ", "– "]
    static let bulletMarker = "- "
    /// The body of a new entry: one empty bullet.
    static let emptyBullet = bulletMarker

    // MARK: Markdown → lines

    static func lines(from markdown: String) -> [RichLine] {
        splitLines(markdown).map(line)
    }

    /// The lines of `text`, split at each "\n" scalar (also the one of a "\r\n" pair, as the text view does).
    static func splitLines(_ text: String) -> [String] {
        text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String(Substring($0)) }
    }

    private static func line(_ source: String) -> RichLine {
        for marker in readMarkers where source.hasPrefix(marker) {
            return RichLine(isBullet: true, runs: runs(Array(source.dropFirst(marker.count))))
        }
        return RichLine(isBullet: false, runs: runs(Array(source)))
    }

    /// The parts of a line's text. Every character is kept, as text or as a mark that `inlineMarkdown` writes back.
    private static func runs(_ chars: [Character]) -> [RichRun] {
        var out: [RichRun] = []
        /// Literal text not yet in `out`.
        var pending = ""
        /// The stars of the open emphasis, and its text so far.
        var open: Int?
        var content = ""

        func emit(_ text: String, _ style: RichStyle) {
            guard !text.isEmpty else { return }
            if let last = out.last, last.style == style {
                out[out.count - 1].text += text
            } else {
                out.append(RichRun(text, style))
            }
        }
        func append(_ text: String) {
            if open == nil { pending += text } else { content += text }
        }

        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count, isASCIIPunctuation(chars[i + 1]) {
                // An escape: both characters are text, and an escaped star is not a mark.
                append(String([c, chars[i + 1]]))
                i += 2
                continue
            }
            guard c == "*" else {
                append(String(c))
                i += 1
                continue
            }
            var j = i
            while j < chars.count, chars[j] == "*" { j += 1 }
            let count = j - i
            let before: Character? = i > 0 ? chars[i - 1] : nil
            let after: Character? = j < chars.count ? chars[j] : nil
            let left = isLeftFlanking(before: before, after: after)
            let right = isLeftFlanking(before: after, after: before)
            var remaining = count
            var closed: Int?
            if let size = open {
                if right, count >= size {
                    emit(content, style(size))
                    content = ""
                    open = nil
                    remaining = count - size
                    closed = size
                } else if left, !right {
                    // A new opener: the old one was only text.
                    pending = stars(size) + content
                    content = ""
                    open = nil
                } else {
                    content += stars(count)
                    i = j
                    continue
                }
            }
            if remaining > 0 {
                // Stars left after a close open the next style only when it differs (two runs of one style would join).
                let opens = remaining <= 3 && remaining != closed
                    && isLeftFlanking(before: closed == nil ? before : "*", after: after)
                if opens {
                    emit(pending, [])
                    pending = ""
                    open = remaining
                } else {
                    pending += stars(remaining)
                }
            }
            i = j
        }
        if let size = open { pending += stars(size) + content }
        emit(pending, [])
        return out
    }

    private static func style(_ stars: Int) -> RichStyle {
        switch stars {
        case 1: .italic
        case 2: .bold
        default: [.bold, .italic]
        }
    }

    private static func stars(_ count: Int) -> String { String(repeating: "*", count: count) }

    /// CommonMark left-flanking for a delimiter run between `before` and `after` (nil: the edge of the line, which
    /// counts as whitespace). Right-flanking is the same test mirrored.
    private static func isLeftFlanking(before: Character?, after: Character?) -> Bool {
        guard let after, !after.isWhitespace else { return false }
        guard isPunctuation(after) else { return true }
        guard let before else { return true }
        return before.isWhitespace || isPunctuation(before)
    }

    private static func isPunctuation(_ c: Character) -> Bool {
        if isASCIIPunctuation(c) { return true }
        guard let scalar = c.unicodeScalars.first else { return false }
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation, .initialPunctuation,
            .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
            return true
        default:
            return false
        }
    }

    private static func isASCIIPunctuation(_ c: Character) -> Bool {
        c.isASCII && "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~".contains(c)
    }

    // MARK: Lines → Markdown

    static func markdown(from lines: [RichLine]) -> String {
        lines.map { ($0.isBullet ? bulletMarker : "") + inlineMarkdown($0.runs) }.joined(separator: "\n")
    }

    /// The runs with their marks. Spaces at the ends of a styled run go outside its marks (else the marks would not
    /// be read back); a styled run of only spaces is written plain.
    static func inlineMarkdown(_ runs: [RichRun]) -> String {
        var out = ""
        for run in merged(runs) {
            let marks = stars(run.style.contains(.bold) ? (run.style.contains(.italic) ? 3 : 2) : run.style.isEmpty ? 0 : 1)
            guard !marks.isEmpty else {
                out += run.text
                continue
            }
            let lead = run.text.prefix(while: \.isWhitespace)
            let rest = run.text.dropFirst(lead.count)
            let trailCount = rest.reversed().prefix(while: \.isWhitespace).count
            let core = rest.dropLast(trailCount)
            out += lead
            if !core.isEmpty { out += marks + core + marks }
            out += rest.suffix(trailCount)
        }
        return out
    }

    /// Adjacent runs of one style joined; empty runs dropped.
    static func merged(_ runs: [RichRun]) -> [RichRun] {
        var result: [RichRun] = []
        for run in runs where !run.text.isEmpty {
            if let last = result.last, last.style == run.style {
                result[result.count - 1].text += run.text
            } else {
                result.append(run)
            }
        }
        return result
    }

    // MARK: Blank text

    /// Nothing written: only spaces, empty lines and empty bullets.
    static func isBlank(_ markdown: String) -> Bool {
        lines(from: markdown).allSatisfy { $0.text.allSatisfy(\.isWhitespace) }
    }

    /// The Markdown without the empty bullets at its end (a list left open when the entry is saved). Nothing else
    /// changes.
    static func droppingTrailingEmptyBullets(_ markdown: String) -> String {
        var lines = splitLines(markdown)
        while let last = lines.last {
            let parsed = line(last)
            guard parsed.isBullet, parsed.text.allSatisfy(\.isWhitespace) else { break }
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Text from the "Your day" card

    /// `prompt` on one line, as a plain line at the end, and an empty line under it for the answer. The blank lines at
    /// the end (only spaces, empty lines, empty bullets) go first.
    static func appendingPrompt(_ prompt: String, to markdown: String) -> String {
        appending(DayText.oneLine(prompt) + "\n", to: markdown)
    }

    /// `text` on one line, as a bullet at the end, and a new empty bullet under it. The blank lines at the end go
    /// first.
    static func appendingBullet(_ text: String, to markdown: String) -> String {
        appending(bulletMarker + DayText.oneLine(text) + "\n" + bulletMarker, to: markdown)
    }

    /// `tail` on a new line after the text without its blank lines at the end; `tail` alone when nothing is left.
    private static func appending(_ tail: String, to markdown: String) -> String {
        var lines = splitLines(markdown)
        while let last = lines.last, line(last).text.allSatisfy(\.isWhitespace) {
            lines.removeLast()
        }
        let rest = lines.joined(separator: "\n")
        return rest.isEmpty ? tail : rest + "\n" + tail
    }
}
