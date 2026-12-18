import Foundation
import SwiftUI

/// The Text style choices of the editor. Each writes plain Markdown into the entry body: `**bold**`, `*italic*` and
/// `- ` at the start of list lines.
enum TextStyle: String, CaseIterable, Sendable {
    case bold, italic, list

    var title: String {
        switch self {
        case .bold: "Bold"
        case .italic: "Italic"
        case .list: "List"
        }
    }

    var systemImage: String {
        switch self {
        case .bold: "bold"
        case .italic: "italic"
        case .list: "list.bullet"
        }
    }
}

/// The body text after a Text style change, and the selection to show in it. Offsets count UTF-16 code units, as
/// `String.Index(utf16Offset:in:)` does.
struct StyledText: Equatable, Sendable {
    var text: String
    var selection: Range<Int>
}

/// Text style changes on raw Markdown. The text stays plain and editable: a change only adds or removes the markers
/// around the selected words (or at the start of the selected lines), and never escapes anything. A single newline
/// stays a single newline.
///
/// - Bold and italic work on the selected words of each line (spaces at the ends stay outside the markers, so the
///   Markdown stays valid). With no selection, they work on the word at the cursor; between words, they add an empty
///   pair of markers with the cursor inside. When the words already have that style (markers next to them, or
///   selected with them), the markers go. Bold inside italic gives `***both***`, and each style comes off on its own.
/// - List adds `- ` to each selected line that has text (to the cursor's line when it is empty), or removes the list
///   marker from all of them when every one has one (`- `, `* `, `+ `, `• ` or `– `).
enum MarkdownEditing {
    private static let star: UInt16 = 42  // *
    private static let newline: UInt16 = 10
    private static let carriageReturn: UInt16 = 13
    /// The list markers that are taken out by List: what this editor writes, and what imported text uses.
    static let listMarkers = ["- ", "* ", "+ ", "• ", "– "]

    static func toggle(_ style: TextStyle, in text: String, selection: Range<Int>) -> StyledText {
        switch style {
        case .bold: toggleEmphasis(text, selection, size: 2)
        case .italic: toggleEmphasis(text, selection, size: 1)
        case .list: toggleList(text, selection)
        }
    }

    /// True when the selected words (or the cursor's word, or its lines for List) already have `style`.
    static func isActive(_ style: TextStyle, in text: String, selection: Range<Int>) -> Bool {
        let units = Array(text.utf16)
        let selection = clamp(selection, units.count)
        switch style {
        case .bold, .italic:
            let size = style == .bold ? 2 : 1
            let cores = emphasisCores(text, units, selection)
            return !cores.isEmpty && cores.allSatisfy { hasEmphasis(units, $0, size: size) }
        case .list:
            let lines = listLines(units, selection)
            let filled = lines.filter { !$0.isBlank }
            return !filled.isEmpty && filled.allSatisfy { $0.marker != nil }
        }
    }

    // MARK: Index helpers

    /// The UTF-16 offsets of a range of `text`'s indices.
    static func offsets(of range: Range<String.Index>, in text: String) -> Range<Int> {
        // A selection from before the last change can reach past the end.
        let upper = min(range.upperBound, text.endIndex)
        let lower = min(range.lowerBound, upper)
        return lower.utf16Offset(in: text)..<upper.utf16Offset(in: text)
    }

    /// `text`'s indices for UTF-16 offsets (clamped to the text).
    static func indices(of range: Range<Int>, in text: String) -> Range<String.Index> {
        let count = text.utf16.count
        let lower = String.Index(utf16Offset: min(max(range.lowerBound, 0), count), in: text)
        let upper = String.Index(utf16Offset: min(max(range.upperBound, 0), count), in: text)
        return lower..<max(lower, upper)
    }

    private static func clamp(_ range: Range<Int>, _ count: Int) -> Range<Int> {
        let lower = min(max(range.lowerBound, 0), count)
        let upper = min(max(range.upperBound, lower), count)
        return lower..<upper
    }

    // MARK: Bold and italic

    private static func toggleEmphasis(_ text: String, _ selection: Range<Int>, size: Int) -> StyledText {
        var units = Array(text.utf16)
        let selection = clamp(selection, units.count)
        let cores = emphasisCores(text, units, selection)
        guard !cores.isEmpty else {
            return emptyPair(units, at: selection.lowerBound, size: size)
        }
        let remove = cores.allSatisfy { hasEmphasis(units, $0, size: size) }
        let markers = [UInt16](repeating: star, count: size)
        var shift = 0
        var newCores: [Range<Int>] = []
        // Front to back; `shift` keeps later offsets right.
        for core in cores {
            let lower = core.lowerBound + shift
            let upper = core.upperBound + shift
            if remove {
                units.removeSubrange(upper..<(upper + size))
                units.removeSubrange((lower - size)..<lower)
                newCores.append((lower - size)..<(upper - size))
                shift -= 2 * size
            } else if !hasEmphasis(units, lower..<upper, size: size) {
                units.insert(contentsOf: markers, at: upper)
                units.insert(contentsOf: markers, at: lower)
                newCores.append((lower + size)..<(upper + size))
                shift += 2 * size
            } else {
                newCores.append(lower..<upper)
            }
        }
        if selection.isEmpty {
            // The cursor stays where it was in the word.
            let caret = selection.lowerBound + (remove ? -size : size)
            return StyledText(text: string(units), selection: caret..<caret)
        }
        let first = newCores.first?.lowerBound ?? 0
        let last = newCores.last?.upperBound ?? first
        return StyledText(text: string(units), selection: first..<last)
    }

    /// The cursor is between words: an empty pair goes in (or an empty pair around the cursor comes out).
    private static func emptyPair(_ units: [UInt16], at offset: Int, size: Int) -> StyledText {
        var units = units
        let before = starRun(units, endingAt: offset)
        let after = starRun(units, startingAt: offset)
        if has(min(before, after), size: size) {
            units.removeSubrange(offset..<(offset + size))
            units.removeSubrange((offset - size)..<offset)
            return StyledText(text: string(units), selection: (offset - size)..<(offset - size))
        }
        let markers = [UInt16](repeating: star, count: size)
        units.insert(contentsOf: markers + markers, at: offset)
        return StyledText(text: string(units), selection: (offset + size)..<(offset + size))
    }

    /// The runs of stars around `core` show the style: two or more for bold, an odd count for italic.
    private static func hasEmphasis(_ units: [UInt16], _ core: Range<Int>, size: Int) -> Bool {
        has(min(starRun(units, endingAt: core.lowerBound), starRun(units, startingAt: core.upperBound)), size: size)
    }

    private static func has(_ run: Int, size: Int) -> Bool {
        size == 2 ? run >= 2 : run % 2 == 1
    }

    private static func starRun(_ units: [UInt16], endingAt offset: Int) -> Int {
        var count = 0
        while offset - count - 1 >= 0, units[offset - count - 1] == star { count += 1 }
        return count
    }

    private static func starRun(_ units: [UInt16], startingAt offset: Int) -> Int {
        var count = 0
        while offset + count < units.count, units[offset + count] == star { count += 1 }
        return count
    }

    /// The parts to style: for a selection, its part of each line without the spaces at the ends, a list marker at
    /// the start of the line, or the stars at its ends; for a cursor, the word it is in or next to. Empty when there is
    /// nothing to style.
    private static func emphasisCores(_ text: String, _ units: [UInt16], _ selection: Range<Int>) -> [Range<Int>] {
        if selection.isEmpty {
            return word(at: selection.lowerBound, in: text).map { [$0] } ?? []
        }
        var cores: [Range<Int>] = []
        var start = selection.lowerBound
        while start <= selection.upperBound {
            var end = start
            while end < selection.upperBound, !isLineBreak(units[end]) { end += 1 }
            if let core = core(units, start..<end) { cores.append(core) }
            if end >= selection.upperBound { break }
            start = end + 1
        }
        return cores
    }

    private static func core(_ units: [UInt16], _ part: Range<Int>) -> Range<Int>? {
        var lower = part.lowerBound
        var upper = part.upperBound
        while lower < upper, isSpace(units[lower]) { lower += 1 }
        while upper > lower, isSpace(units[upper - 1]) { upper -= 1 }
        // A list marker at the start of the line stays outside.
        let lineStart = lineStart(units, lower)
        if (lineStart..<lower).allSatisfy({ isSpace(units[$0]) }),
            let marker = listMarker(units, at: lower, end: upper)
        {
            lower += marker
            while lower < upper, isSpace(units[lower]) { lower += 1 }
        }
        // Stars selected with the words count as their markers.
        var inner = lower
        var innerUpper = upper
        while inner < innerUpper, units[inner] == star { inner += 1 }
        while innerUpper > inner, units[innerUpper - 1] == star { innerUpper -= 1 }
        guard inner < innerUpper else { return nil }
        return inner..<innerUpper
    }

    /// The word at `offset` (letters, digits and apostrophes), as UTF-16 offsets; nil between words.
    private static func word(at offset: Int, in text: String) -> Range<Int>? {
        func isWord(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "'" || character == "’"
                || character.unicodeScalars.allSatisfy { $0.properties.generalCategory == .nonspacingMark }
        }
        let caret = String.Index(utf16Offset: offset, in: text)
        var lower = caret
        while lower > text.startIndex {
            let previous = text.index(before: lower)
            guard isWord(text[previous]) else { break }
            lower = previous
        }
        var upper = caret
        while upper < text.endIndex, isWord(text[upper]) { upper = text.index(after: upper) }
        guard lower < upper else { return nil }
        return lower.utf16Offset(in: text)..<upper.utf16Offset(in: text)
    }

    // MARK: Lists

    private struct Line {
        var start: Int
        var end: Int
        /// Where the text starts after the indent.
        var content: Int
        /// The length of the list marker at `content`, if any.
        var marker: Int?
        var isBlank: Bool
    }

    private static func toggleList(_ text: String, _ selection: Range<Int>) -> StyledText {
        var units = Array(text.utf16)
        let selection = clamp(selection, units.count)
        let lines = listLines(units, selection)
        let filled = lines.filter { !$0.isBlank }
        let remove = !filled.isEmpty && filled.allSatisfy { $0.marker != nil }
        // Back to front, so the earlier offsets stay right; each change is kept to move the selection.
        var changes: [(at: Int, removed: Int, inserted: Int)] = []
        let targets = filled.isEmpty ? lines : filled
        for line in targets.reversed() {
            if remove, let marker = line.marker {
                units.removeSubrange(line.content..<(line.content + marker))
                changes.append((line.content, marker, 0))
            } else if !remove, line.marker == nil {
                units.insert(contentsOf: Array("- ".utf16), at: line.content)
                changes.append((line.content, 0, 2))
            }
        }
        func moved(_ offset: Int) -> Int {
            var result = offset
            for change in changes {
                if offset >= change.at + change.removed {
                    result += change.inserted - change.removed
                } else if offset > change.at {
                    result -= offset - change.at
                }
            }
            return result
        }
        let lower = moved(selection.lowerBound)
        let upper = max(lower, moved(selection.upperBound))
        return StyledText(text: string(units), selection: lower..<upper)
    }

    /// The lines the selection touches. A selection that ends at the start of a line leaves that line out.
    private static func listLines(_ units: [UInt16], _ selection: Range<Int>) -> [Line] {
        var last = selection.upperBound
        if !selection.isEmpty, last > selection.lowerBound, last <= units.count, last > 0, isLineBreak(units[last - 1]) {
            last -= 1
        }
        var lines: [Line] = []
        var start = lineStart(units, selection.lowerBound)
        while true {
            var end = start
            while end < units.count, !isLineBreak(units[end]) { end += 1 }
            var content = start
            while content < end, isSpace(units[content]) { content += 1 }
            lines.append(
                Line(
                    start: start, end: end, content: content, marker: listMarker(units, at: content, end: end),
                    isBlank: content == end))
            if end >= last || end >= units.count { break }
            start = end + 1
        }
        return lines
    }

    private static func listMarker(_ units: [UInt16], at offset: Int, end: Int) -> Int? {
        for marker in listMarkers {
            let markerUnits = Array(marker.utf16)
            guard offset + markerUnits.count <= end else { continue }
            if Array(units[offset..<(offset + markerUnits.count)]) == markerUnits { return markerUnits.count }
        }
        return nil
    }

    private static func lineStart(_ units: [UInt16], _ offset: Int) -> Int {
        var start = min(offset, units.count)
        while start > 0, !isLineBreak(units[start - 1]) { start -= 1 }
        return start
    }

    private static func isLineBreak(_ unit: UInt16) -> Bool { unit == newline || unit == carriageReturn }

    private static func isSpace(_ unit: UInt16) -> Bool { unit == 32 || unit == 9 || unit == 0xA0 }

    private static func string(_ units: [UInt16]) -> String { String(decoding: units, as: UTF16.self) }
}

/// Markdown entry text for reading: bold, italic, inline code and links show styled; every newline stays a line break
/// (imported Apple Journal text relies on single newlines); a list line starts with a bullet. Nothing else of
/// Markdown is read (a `#` line stays as it is).
enum MarkdownRendering {
    static func attributed(_ markdown: String) -> AttributedString {
        let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let indent = line.prefix { $0 == " " || $0 == "\t" }
            let rest = line.dropFirst(indent.count)
            for marker in ["- ", "* ", "+ "] where rest.hasPrefix(marker) {
                return String(indent) + "• " + String(rest.dropFirst(marker.count))
            }
            return String(line)
        }
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        let source = lines.joined(separator: "\n")
        return (try? AttributedString(markdown: source, options: options)) ?? AttributedString(markdown)
    }
}

/// An entry's Markdown text, styled (`MarkdownRendering`). For the reading view.
struct MarkdownText: View {
    let markdown: String

    init(_ markdown: String) {
        self.markdown = markdown
    }

    var body: some View {
        Text(MarkdownRendering.attributed(markdown))
    }
}
