import Foundation
import Testing
@testable import OpenJournal

/// Text style on raw Markdown, and Markdown for reading. In the cases, `[` and `]` mark the selection and `|` the cursor.
struct MarkdownTextTests {
    /// Applies `style` to `marked` and gives the result with its selection marked the same way.
    private func apply(_ style: TextStyle, _ marked: String) -> String {
        let (text, selection) = Self.parse(marked)
        let result = MarkdownEditing.toggle(style, in: text, selection: selection)
        return Self.mark(result.text, result.selection)
    }

    private func active(_ style: TextStyle, _ marked: String) -> Bool {
        let (text, selection) = Self.parse(marked)
        return MarkdownEditing.isActive(style, in: text, selection: selection)
    }

    static func parse(_ marked: String) -> (String, Range<Int>) {
        var text = ""
        var lower: Int?
        var upper: Int?
        for character in marked {
            switch character {
            case "|":
                lower = text.utf16.count
                upper = lower
            case "[": lower = text.utf16.count
            case "]": upper = text.utf16.count
            default: text.append(character)
            }
        }
        let start = lower ?? text.utf16.count
        return (text, start..<(upper ?? start))
    }

    static func mark(_ text: String, _ selection: Range<Int>) -> String {
        var units = Array(text.utf16)
        if selection.isEmpty {
            units.insert(contentsOf: Array("|".utf16), at: selection.lowerBound)
        } else {
            units.insert(contentsOf: Array("]".utf16), at: selection.upperBound)
            units.insert(contentsOf: Array("[".utf16), at: selection.lowerBound)
        }
        return String(decoding: units, as: UTF16.self)
    }

    @Test func boldAndItalicTogglesWritePlainMarkdown() {
        // Selected words.
        #expect(apply(.bold, "Cold and [bright]") == "Cold and **[bright]**")
        #expect(apply(.bold, "Cold and **[bright]**") == "Cold and [bright]")
        // Selected with their markers.
        #expect(apply(.bold, "Cold and [**bright**]") == "Cold and [bright]")
        // Spaces at the ends stay outside the markers (else it is not valid Markdown).
        #expect(apply(.bold, "Cold [and bright ]today") == "Cold **[and bright]** today")
        // The cursor in a word: that word, and the cursor stays in place.
        #expect(apply(.bold, "Cold and bri|ght") == "Cold and **bri|ght**")
        #expect(apply(.bold, "Cold and **bri|ght**") == "Cold and bri|ght")
        #expect(apply(.bold, "bright|") == "**bright|**")
        // The cursor between words: an empty pair to type into, and back.
        #expect(apply(.bold, "Cold | bright") == "Cold **|** bright")
        #expect(apply(.bold, "Cold **|** bright") == "Cold | bright")
        #expect(apply(.italic, "|") == "*|*")
        // Italic and bold each come on and off on their own.
        #expect(apply(.italic, "[bright]") == "*[bright]*")
        #expect(apply(.bold, "*[bright]*") == "***[bright]***")
        #expect(apply(.italic, "**[bright]**") == "***[bright]***")
        #expect(apply(.italic, "***[bright]***") == "**[bright]**")
        #expect(apply(.bold, "***[bright]***") == "*[bright]*")
        #expect(apply(.italic, "*[bright]*") == "[bright]")
        // Bold is not taken for italic, nor italic for bold.
        #expect(active(.bold, "**[bright]**") && !active(.italic, "**[bright]**"))
        #expect(active(.italic, "*[bright]*") && !active(.bold, "*[bright]*"))
        #expect(active(.bold, "***[bright]***") && active(.italic, "***[bright]***"))
        #expect(!active(.bold, "[bright]"))
        // Over several lines: each line on its own; blank lines and list markers stay outside.
        #expect(apply(.bold, "[one\ntwo]") == "**[one**\n**two]**")
        #expect(apply(.bold, "[one\n\ntwo]") == "**[one**\n\n**two]**")
        #expect(apply(.bold, "**[one**\n**two]**") == "[one\ntwo]")
        #expect(apply(.bold, "[- milk\n- eggs]") == "- **[milk**\n- **eggs]**")
        // A selection of only spaces is the cursor at its start.
        #expect(apply(.bold, "a[  ]b") == "a**|**  b")
    }

    @Test func togglesKeepNewlinesAndAddNoEscapes() {
        // A single newline stays a single newline (imported Apple Journal text relies on it).
        #expect(apply(.bold, "Grateful for:\na [morning]\nwith no plans") == "Grateful for:\na **[morning]**\nwith no plans")
        // Characters that Markdown could escape are left as they are.
        #expect(apply(.italic, "1. [first] item #tag_with_under (a)") == "1. *[first]* item #tag_with_under (a)")
        let plain = "Price: 3*4 = 12 \\ path_name # not a title"
        #expect(MarkdownEditing.toggle(.bold, in: plain, selection: 0..<5).text == "**Price**: 3*4 = 12 \\ path_name # not a title")
        // Emoji and accents (two UTF-16 units) do not shift the markers.
        #expect(apply(.bold, "Oi 👋 [você]") == "Oi 👋 **[você]**")
        #expect(apply(.bold, "Oi 👋 voc|ê") == "Oi 👋 **voc|ê**")
    }

    @Test func listToggleAddsAndRemovesDashLines() {
        #expect(apply(.list, "|Milk") == "- |Milk")
        #expect(apply(.list, "Milk\nEg|gs\nBread") == "Milk\n- Eg|gs\nBread")
        #expect(apply(.list, "[Milk\nEggs]") == "- [Milk\n- Eggs]")
        #expect(apply(.list, "[- Milk\n- Eggs]") == "[Milk\nEggs]")
        // Lines that already are list lines keep their marker; the others get one.
        #expect(apply(.list, "[- Milk\nEggs]") == "[- Milk\n- Eggs]")
        // Blank lines stay blank.
        #expect(apply(.list, "[Milk\n\nEggs]") == "- [Milk\n\n- Eggs]")
        // An empty line under the cursor starts a list.
        #expect(apply(.list, "Shopping\n|") == "Shopping\n- |")
        // The indent stays; imported dashes count as list markers.
        #expect(apply(.list, "[  - figs\n– cheese]") == "[  figs\ncheese]")
        // A selection that ends at the start of a line leaves that line out.
        #expect(apply(.list, "[Milk\n]Eggs") == "- [Milk\n]Eggs")
        #expect(active(.list, "- Mi|lk"))
        #expect(!active(.list, "[- Milk\nEggs]"))
        #expect(!active(.list, "|"))
    }

    @Test func readingKeepsSingleNewlinesAndStyles() throws {
        let body = "Grateful for:\n– a morning\n- Ana **laughing**\nthe *long* way\n\n# not a title\n1. kept"
        let text = MarkdownRendering.attributed(body)
        // Every newline stays a line break; list lines get a bullet; nothing else changes.
        #expect(
            String(text.characters)
                == "Grateful for:\n– a morning\n• Ana laughing\nthe long way\n\n# not a title\n1. kept")
        let bold = try #require(text.range(of: "laughing"))
        #expect(text[bold].inlinePresentationIntent == .stronglyEmphasized)
        let italic = try #require(text.range(of: "long"))
        #expect(text[italic].inlinePresentationIntent == .emphasized)
        let plain = try #require(text.range(of: "Grateful"))
        #expect(text[plain].inlinePresentationIntent == nil)
        // Text that is not valid Markdown still shows.
        #expect(String(MarkdownRendering.attributed("a **b").characters) == "a **b")
    }
}
