import Foundation
import Testing
import UIKit
@testable import OpenJournal

/// The editor's text view: bullets as lists and bold and italic as fonts, Markdown back only after an edit, and
/// Return, Backspace, the Text style choices, paste and undo on bullets.
@MainActor
struct RichTextControllerTests {
    /// A controller with its text view in a window (for the first responder and the undo manager), and the edits it
    /// handed back.
    @MainActor
    final class Rig {
        let controller = RichTextController()
        let window: UIWindow
        var edits: [String] = []

        init(_ markdown: String) throws {
            let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
            // As `RichTextEditor` does: the edit handler is set before the load.
            controller.onEdit = { [unowned self] in edits.append($0) }
            controller.load(markdown)
            textView.frame = window.bounds
            window.addSubview(textView)
            window.isHidden = false
        }

        var textView: RichTextView { controller.textView }
        var markdown: String { controller.markdown }
        /// For each line of the text view: a bullet or not.
        var bullets: [Bool] { RichTextStorage.lines(textView.textStorage).map(\.isBullet) }

        func place(_ location: Int, length: Int = 0) {
            textView.selectedRange = NSRange(location: location, length: length)
        }

        /// Types `text` one key at a time, as the keyboard does.
        func type(_ text: String) {
            for character in text { textView.insertText(String(character)) }
        }

        func font(at location: Int) -> UIFont? {
            textView.textStorage.attribute(.font, at: location, effectiveRange: nil) as? UIFont
        }

        /// Ends the current event, so the next change is its own undo step.
        func endEvent() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        isolated deinit {
            window.isHidden = true
        }
    }

    static let imported = "Grateful for:\n* figs\n+ the cheese man\n• rain\n– **Ana** *laughing*\n\\*not\\* _this_\n- "

    @Test func openingWritesNothingBack() throws {
        let rig = try Rig(Self.imported)
        #expect(rig.markdown == Self.imported)
        // Shown without marks: bullets as lists, bold and italic as fonts, other marks ("• ", "– ", "\\*", "_") as typed.
        #expect(
            rig.textView.text == "Grateful for:\nfigs\nthe cheese man\n• rain\n– Ana laughing\n\\*not\\* _this_\n\n")
        #expect(rig.bullets == [false, true, true, false, false, false, true])
        let ana = (rig.textView.text as NSString).range(of: "Ana").location
        #expect(rig.font(at: ana)?.fontDescriptor.symbolicTraits.contains(.traitBold) == true)

        // Focus, the cursor, a selection, larger text and leaving: no edit.
        rig.textView.becomeFirstResponder()
        rig.place(3)
        rig.place(0, length: 10)
        rig.place(500)
        let size = rig.font(at: 0)?.pointSize ?? 0
        rig.textView.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        rig.textView.layoutIfNeeded()
        rig.endEvent()
        #expect((rig.font(at: 0)?.pointSize ?? 0) > size)
        rig.textView.resignFirstResponder()
        #expect(rig.edits.isEmpty)
        #expect(rig.markdown == Self.imported)

        // A real edit: Markdown with "- " for every bullet; "• " and "– " lines stay as they were.
        let rain = (rig.textView.text as NSString).range(of: "rain").location
        rig.place(rain + 4)
        rig.type("s")
        #expect(
            rig.edits == ["Grateful for:\n- figs\n- the cheese man\n• rains\n– **Ana** *laughing*\n\\*not\\* _this_\n- "])
    }

    @Test func newEntryShowsOneEmptyBulletWithTheCursorAfterIt() async throws {
        let rig = try Rig(RichMarkdown.emptyBullet)
        #expect(rig.textView.text == "\n")
        #expect(rig.bullets == [true])
        // Focus as the editor does for a new entry: the cursor is in the text, after the bullet.
        await rig.controller.focusWhenShown()
        #expect(rig.textView.isFirstResponder && rig.controller.isEditing)
        #expect(rig.textView.selectedRange == NSRange(location: 0, length: 0))
        // The last newline is not text: the cursor and a selection stop before it.
        rig.place(1)
        #expect(rig.textView.selectedRange == NSRange(location: 0, length: 0))
        rig.textView.selectAll(nil)
        #expect(rig.textView.selectedRange == NSRange(location: 0, length: 0))
        #expect(rig.edits.isEmpty)
        // List shows as on at the cursor.
        #expect(rig.controller.isActive(.list))
    }

    /// "– " (a dialogue dash) and "• " start normal lines: an edit elsewhere keeps them. List is on for them and takes
    /// the marker off, as the raw Markdown editor did; List again makes bullets.
    @Test func dialogueDashesAndTypedBulletsStayText() throws {
        let rig = try Rig("– Vamos? – perguntou ela.\n• feito à mão\n- Gym")
        #expect(rig.bullets == [false, false, true])
        #expect(rig.textView.text == "– Vamos? – perguntou ela.\n• feito à mão\nGym\n")
        rig.place(rig.textView.textStorage.length - 1)
        rig.type(" at 7")
        #expect(rig.edits.last == "– Vamos? – perguntou ela.\n• feito à mão\n- Gym at 7")
        #expect(rig.edits.allSatisfy { $0.hasPrefix("– Vamos? – perguntou ela.\n• feito à mão\n- Gym") })

        rig.place(0, length: 30)
        #expect(rig.controller.isActive(.list))
        rig.controller.toggle(.list)
        #expect(rig.markdown == "Vamos? – perguntou ela.\nfeito à mão\n- Gym at 7")
        #expect(rig.textView.selectedRange == NSRange(location: 0, length: 26))
        rig.controller.toggle(.list)
        #expect(rig.markdown == "- Vamos? – perguntou ela.\n- feito à mão\n- Gym at 7")
    }

    @Test func returnAddsABulletAndEndsTheListOnAnEmptyOne() throws {
        let rig = try Rig(RichMarkdown.emptyBullet)
        rig.textView.becomeFirstResponder()
        rig.type("Gym")
        #expect(rig.markdown == "- Gym")
        rig.type("\n")
        #expect(rig.markdown == "- Gym\n- ")
        rig.type("Work\n")
        #expect(rig.markdown == "- Gym\n- Work\n- ")
        // Return on the empty bullet ends the list: that line becomes a normal line.
        rig.type("\n")
        #expect(rig.markdown == "- Gym\n- Work\n")
        rig.type("Then a paragraph.")
        #expect(rig.markdown == "- Gym\n- Work\nThen a paragraph.")
        #expect(rig.bullets == [true, true, false])
        // Return on a normal line adds a normal line.
        rig.type("\n")
        #expect(rig.markdown == "- Gym\n- Work\nThen a paragraph.\n")
        // Return inside a bullet makes two bullets.
        rig.place(2)
        rig.type("\n")
        #expect(rig.markdown == "- Gy\n- m\n- Work\nThen a paragraph.\n")
        // Return on an empty bullet between others ends the list there too.
        rig.place(3)
        rig.type("\n")
        #expect(rig.markdown == "- Gy\n- \n- m\n- Work\nThen a paragraph.\n")
        rig.place(3)
        rig.type("\n")
        #expect(rig.markdown == "- Gy\n\n- m\n- Work\nThen a paragraph.\n")
    }

    @Test func backspaceAtTheStartOfABulletRemovesTheBulletAndKeepsTheText() throws {
        let rig = try Rig("- Gym\n- Work\n- ")
        rig.textView.becomeFirstResponder()
        rig.place(4)
        rig.textView.deleteBackward()
        #expect(rig.markdown == "- Gym\nWork\n- ")
        // Then a normal line joins the line above.
        rig.textView.deleteBackward()
        #expect(rig.markdown == "- GymWork\n- ")
        // At the very start of the text.
        rig.place(0)
        rig.textView.deleteBackward()
        #expect(rig.markdown == "GymWork\n- ")
        // An empty bullet: the bullet goes first, then the line.
        rig.place(8)
        rig.textView.deleteBackward()
        #expect(rig.markdown == "GymWork\n")
        rig.textView.deleteBackward()
        #expect(rig.markdown == "GymWork")
        // Inside the text, Backspace deletes a character.
        rig.textView.deleteBackward()
        #expect(rig.markdown == "GymWor")
    }

    @Test func listTogglesBulletsOnTheSelectedLines() throws {
        let rig = try Rig("Grateful for:\nfigs\n\nthe cheese man")
        // Lines with text get a bullet; the empty line between them stays as it is.
        rig.place(14, length: 20)
        #expect(!rig.controller.isActive(.list))
        rig.controller.toggle(.list)
        #expect(rig.markdown == "Grateful for:\n- figs\n\n- the cheese man")
        #expect(rig.controller.isActive(.list))
        rig.controller.toggle(.list)
        #expect(rig.markdown == "Grateful for:\nfigs\n\nthe cheese man")
        // The cursor's line, also an empty one.
        rig.place(2)
        rig.controller.toggle(.list)
        #expect(rig.markdown == "- Grateful for:\nfigs\n\nthe cheese man")
        rig.place(19)
        rig.controller.toggle(.list)
        #expect(rig.markdown == "- Grateful for:\nfigs\n- \nthe cheese man")
        // A selection that ends at the start of a line leaves that line out.
        rig.place(14, length: 5)
        rig.controller.toggle(.list)
        #expect(rig.markdown == "- Grateful for:\n- figs\n- \nthe cheese man")
    }

    @Test func boldAndItalicShowAsFontsAndWriteMarks() throws {
        let rig = try Rig("- Cold and bright")
        // The word at the cursor.
        rig.place(15)
        rig.controller.toggle(.bold)
        #expect(rig.markdown == "- Cold and **bright**")
        #expect(rig.textView.text == "Cold and bright\n")
        #expect(rig.font(at: 9)?.fontDescriptor.symbolicTraits.contains(.traitBold) == true)
        #expect(rig.controller.isActive(.bold) && !rig.controller.isActive(.italic))
        // Selected words; both styles.
        rig.place(0, length: 4)
        rig.controller.toggle(.italic)
        #expect(rig.markdown == "- *Cold* and **bright**")
        rig.place(9, length: 6)
        rig.controller.toggle(.italic)
        #expect(rig.markdown == "- *Cold* and ***bright***")
        #expect(rig.controller.isActive(.bold) && rig.controller.isActive(.italic))
        rig.controller.toggle(.bold)
        #expect(rig.markdown == "- *Cold* and *bright*")
        // Between words: the style is for what is typed next.
        rig.place(15)
        rig.type(" ")
        #expect(rig.controller.isActive(.italic))
        rig.controller.toggle(.italic)
        rig.controller.toggle(.bold)
        #expect(rig.controller.isActive(.bold) && !rig.controller.isActive(.italic))
        rig.type("now")
        #expect(rig.markdown == "- *Cold* and *bright* **now**")
    }

    @Test func pasteInsertsPlainText() throws {
        let rig = try Rig("- Gym\n")
        rig.textView.becomeFirstResponder()
        rig.place(4)
        UIPasteboard.general.string = "- x"
        rig.textView.paste(nil)
        #expect(rig.textView.text == "Gym\n- x\n")
        // Not a bullet in the editor (only the List style makes one).
        #expect(rig.bullets == [true, false])
    }

    /// Undo and redo go one step at a time, in order, across typing and style changes.
    @Test func undoAndRedoGoStepByStep() throws {
        func steps(_ rig: Rig, expectBack back: [String], forward: [String]) throws {
            let undo = try #require(rig.textView.undoManager)
            var undone: [String] = []
            for _ in back where undo.canUndo {
                undo.undo()
                undone.append(rig.markdown)
            }
            #expect(undone == back)
            var redone: [String] = []
            for _ in forward where undo.canRedo {
                undo.redo()
                redone.append(rig.markdown)
            }
            #expect(redone == forward)
        }

        // Typing, Bold, typing.
        let bold = try Rig(RichMarkdown.emptyBullet)
        bold.textView.becomeFirstResponder()
        bold.type("abc")
        bold.endEvent()
        bold.controller.toggle(.bold)
        bold.endEvent()
        bold.type(" def")
        bold.endEvent()
        #expect(bold.markdown == "- **abc def**")
        try steps(
            bold, expectBack: ["- **abc**", "- abc", "- "], forward: ["- abc", "- **abc**", "- **abc def**"])

        // Return, the end of the list, typing.
        let list = try Rig("- Gym")
        list.textView.becomeFirstResponder()
        list.place(3)
        list.endEvent()
        list.type("\n")
        list.endEvent()
        list.type("\n")
        list.endEvent()
        list.type("Rest")
        list.endEvent()
        #expect(list.markdown == "- Gym\nRest")
        try steps(
            list, expectBack: ["- Gym\n", "- Gym\n- ", "- Gym"], forward: ["- Gym\n- ", "- Gym\n", "- Gym\nRest"])

        // Backspace at a bullet's start, Italic, typing.
        let italic = try Rig("- Gym\n- Run")
        italic.textView.becomeFirstResponder()
        italic.place(4)
        italic.endEvent()
        italic.textView.deleteBackward()
        italic.endEvent()
        italic.place(7)
        italic.controller.toggle(.italic)
        italic.endEvent()
        italic.type("s")
        italic.endEvent()
        #expect(italic.markdown == "- Gym\n*Runs*")
        try steps(
            italic, expectBack: ["- Gym\n*Run*", "- Gym\nRun", "- Gym\n- Run"],
            forward: ["- Gym\nRun", "- Gym\n*Run*", "- Gym\n*Runs*"])
    }

    @Test func undoAndRedoBulletChanges() throws {
        let rig = try Rig("- Gym\n- ")
        rig.textView.becomeFirstResponder()
        rig.place(4)
        rig.endEvent()
        rig.type("\n")
        #expect(rig.markdown == "- Gym\n")
        rig.endEvent()
        let undo = try #require(rig.textView.undoManager)
        #expect(undo.canUndo)
        undo.undo()
        #expect(rig.markdown == "- Gym\n- ")
        undo.redo()
        #expect(rig.markdown == "- Gym\n")
        rig.endEvent()
        // The List style too.
        rig.place(0)
        rig.controller.toggle(.list)
        #expect(rig.markdown == "Gym\n")
        rig.endEvent()
        undo.undo()
        #expect(rig.markdown == "- Gym\n")
    }

    // MARK: Dictation

    /// Dictated phrases go in at the cursor: on a new entry's empty bullet the first phrase is its text and each next
    /// phrase a new bullet. The cursor stays after the last phrase, each phrase hands its Markdown to `onEdit`, and an
    /// empty phrase adds nothing. The keyboard can be down: the text view need not be the first responder.
    @Test func dictatedPhrasesBecomeBullets() throws {
        let rig = try Rig(RichMarkdown.emptyBullet)
        rig.controller.insertPhrase("Went to the gym")
        #expect(rig.markdown == "- Went to the gym")
        rig.controller.insertPhrase("  Lunch   with Ana ")
        #expect(rig.markdown == "- Went to the gym\n- Lunch with Ana")
        #expect(rig.textView.text == "Went to the gym\nLunch with Ana\n")
        #expect(rig.bullets == [true, true])
        #expect(rig.textView.selectedRange == NSRange(location: 30, length: 0))
        #expect(rig.edits == ["- Went to the gym", "- Went to the gym\n- Lunch with Ana"])
        rig.controller.insertPhrase(" \n ")
        #expect(rig.edits.count == 2)

        // In the middle of a list: the next bullet after the cursor's one, then the next after that.
        let list = try Rig("- Gym\n- Rest")
        list.place(3)
        list.controller.insertPhrase("Lunch")
        list.controller.insertPhrase("Swim")
        #expect(list.markdown == "- Gym\n- Lunch\n- Swim\n- Rest")
        #expect(list.textView.selectedRange == NSRange(location: 14, length: 0))

        // Outside a list, phrases join the cursor's line with one space.
        let line = try Rig("Slow day")
        line.place(8)
        line.controller.insertPhrase("with rain")
        line.controller.insertPhrase("and tea")
        #expect(line.markdown == "Slow day with rain and tea")
        #expect(line.textView.selectedRange == NSRange(location: 26, length: 0))
    }

    /// At the start of a line's text with text after the cursor, one space goes after the phrase and the cursor stays
    /// before it, so the next phrase follows the first one.
    @Test func phraseAtTheLineStartKeepsASpaceBeforeTheText() throws {
        let line = try Rig("Slow day")
        line.place(0)
        line.controller.insertPhrase("A")
        #expect(line.markdown == "A Slow day")
        #expect(line.textView.selectedRange == NSRange(location: 1, length: 0))
        line.controller.insertPhrase("very")
        #expect(line.markdown == "A very Slow day")

        let bullet = try Rig("- Gym")
        bullet.place(0)
        bullet.controller.insertPhrase("Run")
        #expect(bullet.markdown == "- Run Gym")
        bullet.controller.insertPhrase("Swim")
        #expect(bullet.markdown == "- Run\n- Swim Gym")

        // A space already there: no second one.
        let spaced = try Rig(" day")
        spaced.place(0)
        spaced.controller.insertPhrase("Slow")
        #expect(spaced.markdown == "Slow day")
    }

    /// Outside a list, a phrase after a space (the user typed "Today I ") goes in without one more: never two spaces.
    @Test func phraseAfterASpaceAddsNoSecondSpace() throws {
        let line = try Rig("Today I ")
        line.place(8)
        line.controller.insertPhrase("went to the gym")
        #expect(line.markdown == "Today I went to the gym")
        line.controller.insertPhrase("with Ana")
        #expect(line.markdown == "Today I went to the gym with Ana")
        #expect(line.textView.selectedRange == NSRange(location: 32, length: 0))
        #expect(!line.markdown.contains("  "))
    }

    /// Text that the keyboard still composes (marked text) is committed first, and the line is read after the commit:
    /// the composed word stays the bullet's text, and the phrase becomes the next bullet.
    @Test func markedTextIsCommittedBeforeThePhrase() throws {
        let rig = try Rig(RichMarkdown.emptyBullet)
        rig.textView.becomeFirstResponder()
        rig.textView.setMarkedText("Gym", selectedRange: NSRange(location: 3, length: 0))
        #expect(rig.textView.markedTextRange != nil)
        rig.controller.insertPhrase("Lunch with Ana")
        #expect(rig.textView.markedTextRange == nil)
        #expect(rig.markdown == "- Gym\n- Lunch with Ana")
        #expect(rig.textView.selectedRange == NSRange(location: 18, length: 0))
    }

    /// `insertAtCursor` makes its new lines bullets or normal lines as asked, and each insert is one undo step (the
    /// text view's own), with redo.
    @Test func insertAtCursorIsOneUndoStep() throws {
        let rig = try Rig(RichMarkdown.emptyBullet)
        rig.controller.insertPhrase("Went to the gym")
        rig.endEvent()
        rig.controller.insertPhrase("Lunch with Ana")
        rig.endEvent()
        let undo = try #require(rig.textView.undoManager)
        undo.undo()
        #expect(rig.markdown == "- Went to the gym")
        undo.undo()
        #expect(rig.markdown == "- ")
        undo.redo()
        #expect(rig.markdown == "- Went to the gym")

        let note = try Rig("- Gym")
        note.place(3)
        note.controller.insertAtCursor("\nNote", asBullet: false)
        #expect(note.markdown == "- Gym\nNote")
        #expect(note.bullets == [true, false])
        #expect(note.textView.selectedRange == NSRange(location: 8, length: 0))
        note.endEvent()
        try #require(note.textView.undoManager).undo()
        #expect(note.markdown == "- Gym")

        let topic = try Rig("Gym")
        topic.place(3)
        topic.controller.insertAtCursor("\nRun", asBullet: true)
        #expect(topic.markdown == "Gym\n- Run")
    }
}
