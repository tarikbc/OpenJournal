import Foundation
import SwiftUI

/// The Text style choices of the editor (`RichTextController`). The entry body stores them as Markdown: `**bold**`,
/// `*italic*` and `- ` at the start of list lines (`RichMarkdown`).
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
