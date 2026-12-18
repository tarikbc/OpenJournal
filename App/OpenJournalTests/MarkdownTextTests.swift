import Foundation
import Testing
@testable import OpenJournal

/// Markdown for reading.
struct MarkdownTextTests {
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
