import Foundation
import Testing

@testable import OpenJournalCore

/// Where a dictated phrase goes: in a list each phrase is its own bullet; outside a list it joins the line.
struct VoiceTextTests {
    @Test func phrasesBecomeBullets() {
        // The cursor's bullet has text: the phrase starts a new line, which the rich editor turns into a new bullet.
        #expect(VoiceText.insertion("Went to the gym", inList: true, atLineStart: false) == "\nWent to the gym")
        // The cursor is at the start of an empty bullet: the phrase fills it.
        #expect(VoiceText.insertion("Went to the gym", inList: true, atLineStart: true) == "Went to the gym")

        // Two phrases in a row after "- Coffee": each one is its own bullet after the cursor's bullet.
        var text = "- Coffee"
        text += VoiceText.insertion("Went to the gym", inList: true, atLineStart: false)
        text += VoiceText.insertion("Lunch with Ana", inList: true, atLineStart: false)
        #expect(text == "- Coffee\nWent to the gym\nLunch with Ana")
    }

    @Test func phrasesJoinPlainLine() {
        // After text on the line: one space between.
        #expect(VoiceText.insertion("went to the gym", inList: false, atLineStart: false) == " went to the gym")
        // At the start of a line: no space.
        #expect(VoiceText.insertion("Went to the gym", inList: false, atLineStart: true) == "Went to the gym")

        var text = "Today I"
        text += VoiceText.insertion("went to the gym.", inList: false, atLineStart: false)
        text += VoiceText.insertion("Then lunch with Ana.", inList: false, atLineStart: false)
        #expect(text == "Today I went to the gym. Then lunch with Ana.")
    }

    /// Outside a list, after a space the phrase goes in without one more: never two spaces. In a list it is still a new
    /// bullet.
    @Test func noDoubleSpaceAfterASpace() {
        var text = "Today I "
        text += VoiceText.insertion("went to the gym.", inList: false, atLineStart: false, afterSpace: true)
        #expect(text == "Today I went to the gym.")
        #expect(VoiceText.insertion("  Lunch \n", inList: false, atLineStart: false, afterSpace: true) == "Lunch")
        #expect(VoiceText.insertion("Lunch", inList: true, atLineStart: false, afterSpace: true) == "\nLunch")
        #expect(VoiceText.insertion("Lunch", inList: false, atLineStart: true, afterSpace: true) == "Lunch")
        #expect(VoiceText.insertion(" ", inList: false, atLineStart: false, afterSpace: true) == "")
    }

    @Test func emptyPhraseAddsNothing() {
        for phrase in ["", " ", "\n", "\t \n  "] {
            for inList in [true, false] {
                for atLineStart in [true, false] {
                    #expect(VoiceText.insertion(phrase, inList: inList, atLineStart: atLineStart) == "")
                }
            }
        }
    }

    @Test func phraseIsTrimmedToOneLine() {
        #expect(VoiceText.insertion("  Went to\nthe gym \t", inList: false, atLineStart: true) == "Went to the gym")
        #expect(VoiceText.insertion("Lunch\r\nwith\t\tAna", inList: true, atLineStart: false) == "\nLunch with Ana")
        #expect(VoiceText.insertion("a  \n  b", inList: false, atLineStart: false) == " a b")
        // A phrase is never a new list line or a heading on its own: it stays one line of text.
        #expect(!VoiceText.insertion("one\n- two\n# three", inList: true, atLineStart: true).contains("\n"))
    }
}
