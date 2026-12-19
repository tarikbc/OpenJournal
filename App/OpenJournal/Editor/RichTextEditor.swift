import OpenJournalCore
import SwiftUI
import UIKit

extension NSAttributedString.Key {
    /// The `RichStyle` (bold, italic) of the editor's text, as its raw value. The font follows it.
    static let richStyle = NSAttributedString.Key("OpenJournalRichStyle")
}

/// The editor's lines in a text view: one paragraph per line, a bullet as a TextKit 2 list (`NSTextList`, which draws
/// "•" with a hanging indent), bold and italic as fonts with `.richStyle`.
///
/// Every line ends with a newline, also the last one: that last newline is not text. It holds the paragraph style of an
/// empty last line, so an empty bullet at the end shows its bullet (TextKit draws no marker for a last paragraph
/// without characters). The controller keeps the cursor before it.
@MainActor
enum RichTextStorage {
    /// One list for every bullet: they are plain bullets of one level.
    static let list = NSTextList(markerFormat: .disc, options: 0)
    static let bulletStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.textLists = [list]
        return style
    }()
    static let lineStyle = NSParagraphStyle()
    static let newline: unichar = 10

    static func paragraphStyle(bullet: Bool) -> NSParagraphStyle { bullet ? bulletStyle : lineStyle }

    /// The body font in the text size of `traits`, with the style's traits.
    static func font(_ style: RichStyle, traits: UITraitCollection) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        var symbolic: UIFontDescriptor.SymbolicTraits = []
        if style.contains(.bold) { symbolic.insert(.traitBold) }
        if style.contains(.italic) { symbolic.insert(.traitItalic) }
        guard !symbolic.isEmpty, let descriptor = base.fontDescriptor.withSymbolicTraits(symbolic) else { return base }
        return UIFont(descriptor: descriptor, size: 0)
    }

    static func characterAttributes(_ style: RichStyle, traits: UITraitCollection) -> [NSAttributedString.Key: Any] {
        [.font: font(style, traits: traits), .foregroundColor: UIColor.label, .richStyle: style.rawValue]
    }

    static func attributedString(_ lines: [RichLine], traits: UITraitCollection) -> NSAttributedString {
        let text = NSMutableAttributedString()
        for line in lines {
            let paragraph = paragraphStyle(bullet: line.isBullet)
            for run in line.runs {
                var attributes = characterAttributes(run.style, traits: traits)
                attributes[.paragraphStyle] = paragraph
                text.append(NSAttributedString(string: run.text, attributes: attributes))
            }
            var attributes = characterAttributes([], traits: traits)
            attributes[.paragraphStyle] = paragraph
            text.append(NSAttributedString(string: "\n", attributes: attributes))
        }
        return text
    }

    /// The lines of the text view's text (without its last newline). A line is a bullet when its first character (its
    /// newline, when it is empty) has the list, as TextKit draws it.
    static func lines(_ text: NSAttributedString) -> [RichLine] {
        let string = text.string as NSString
        var end = string.length
        if end > 0, string.character(at: end - 1) == newline { end -= 1 }
        var lines: [RichLine] = []
        var start = 0
        while true {
            var stop = start
            while stop < end, string.character(at: stop) != newline { stop += 1 }
            var runs: [RichRun] = []
            if stop > start {
                text.enumerateAttribute(.richStyle, in: NSRange(location: start, length: stop - start)) {
                    value, range, _ in
                    runs.append(RichRun(string.substring(with: range), RichStyle(rawValue: value as? Int ?? 0)))
                }
            }
            lines.append(RichLine(isBullet: isBullet(text, at: start), runs: RichMarkdown.merged(runs)))
            if stop >= end { break }
            start = stop + 1
        }
        return lines
    }

    static func isBullet(_ text: NSAttributedString, at index: Int) -> Bool {
        guard index < text.length else { return false }
        let style = text.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle
        return !(style?.textLists.isEmpty ?? true)
    }

    static func style(_ attributes: [NSAttributedString.Key: Any]) -> RichStyle {
        RichStyle(rawValue: attributes[.richStyle] as? Int ?? 0)
    }
}

/// The editor's text view. Return and Backspace ask the controller first (on a bullet), and paste inserts plain text.
final class RichTextView: UITextView {
    /// Returns true when it handled Return.
    var insertNewlineHandler: (() -> Bool)?
    /// Returns true when it handled Backspace.
    var deleteBackwardHandler: (() -> Bool)?

    override func insertText(_ text: String) {
        if text == "\n", insertNewlineHandler?() == true { return }
        super.insertText(text)
    }

    override func deleteBackward() {
        if deleteBackwardHandler?() == true { return }
        super.deleteBackward()
    }

    /// Plain text only, in the style at the cursor: a pasted "- x" line stays text, and nothing pasted brings its own
    /// lists or fonts. (Not the text view's own paste, whose list handling adds characters.)
    override func paste(_ sender: Any?) {
        guard let string = UIPasteboard.general.string, let range = selectedTextRange else { return }
        replace(range, withText: string)
    }
}

/// The rich text editor of an entry, like Apple Notes: bullets show as "•" with a hanging indent, bold and italic as
/// bold and italic, with no Markdown marks while typing. It loads the entry's Markdown and hands back Markdown
/// (`RichMarkdown`) only after an edit by the user: opening, moving the cursor, focus and a text size change never
/// write. Its edits write `- ` for every bullet.
///
/// - Return on a bullet with text adds a bullet; Return on an empty bullet ends the list there: that line becomes a
///   normal line.
/// - Backspace at the very start of a bullet's text removes the bullet and keeps the text.
/// - Text style: Bold and Italic work on the selection, else on the word at the cursor, else on what is typed next;
///   List toggles bullets on the selected lines (and takes a typed "• " or "– " off). Each is one undo step.
/// - Paste inserts plain text: a pasted "- x" stays text.
///
/// Nothing here logs or stores the text.
@MainActor @Observable
final class RichTextController: NSObject, UITextViewDelegate {
    /// Made on first use: SwiftUI may make a controller for each update of the editor and keep only the first.
    @ObservationIgnored private(set) lazy var textView: RichTextView = makeTextView()
    /// The Markdown that the text view shows: what it loaded, or its last edit.
    @ObservationIgnored private(set) var markdown = ""
    @ObservationIgnored private(set) var hasLoaded = false
    /// Called with the new Markdown after each edit by the user that changes it.
    @ObservationIgnored var onEdit: ((String) -> Void)?
    /// The text view is the first responder.
    private(set) var isEditing = false
    /// The Text style choices that are on at the selection.
    private(set) var activeStyles: Set<TextStyle> = []
    /// The text view's accessibility identifier and label: an entry's text, or a template's (Settings).
    @ObservationIgnored private let identifier: String
    @ObservationIgnored private let label: String

    init(identifier: String = "entryBodyEditor", label: String = "Entry text") {
        self.identifier = identifier
        self.label = label
        super.init()
    }

    private func makeTextView() -> RichTextView {
        let view = RichTextView(usingTextLayoutManager: true)
        view.delegate = self
        view.allowsEditingTextAttributes = false
        view.backgroundColor = .clear
        view.keyboardDismissMode = .interactive
        view.adjustsFontForContentSizeCategory = false
        view.accessibilityIdentifier = identifier
        view.accessibilityLabel = label
        view.insertNewlineHandler = { [weak self] in self?.insertNewline() ?? false }
        view.deleteBackwardHandler = { [weak self] in self?.removeBulletAtLineStart() ?? false }
        view.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { [weak self] (_: RichTextView, _) in
            self?.refreshFonts()
        }
        return view
    }

    // MARK: Loading

    /// Shows `markdown`, with the cursor at the end of the text. Writes nothing back.
    func load(_ markdown: String) {
        self.markdown = markdown
        hasLoaded = true
        let text = RichTextStorage.attributedString(RichMarkdown.lines(from: markdown), traits: textView.traitCollection)
        textView.attributedText = text
        textView.selectedRange = NSRange(location: textEnd, length: 0)
        refreshTypingAttributes()
        updateActiveStyles()
    }

    func focus() {
        textView.becomeFirstResponder()
    }

    /// Puts the cursor in the text (after a new entry's empty bullet, with the keyboard up) as soon as the text view is
    /// on screen: a sheet may still be presenting it. Tries for about a second.
    func focusWhenShown() async {
        for _ in 0..<20 {
            if textView.window != nil, textView.isFirstResponder || textView.becomeFirstResponder() { return }
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }
        }
    }

    // MARK: Text view delegate

    func textViewDidBeginEditing(_ textView: UITextView) {
        isEditing = true
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        isEditing = false
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        keepSelectionInText()
        if textView.markedTextRange == nil { refreshTypingAttributes() }
        updateActiveStyles()
    }

    func textViewDidChange(_ textView: UITextView) {
        textChanged()
    }

    // MARK: Text style

    func isActive(_ style: TextStyle) -> Bool {
        switch style {
        case .bold: hasEmphasis(.bold)
        case .italic: hasEmphasis(.italic)
        case .list: listTargets().allSatisfy(isListed)
        }
    }

    /// Applies a Text style choice at the selection (see the type's notes) and puts the focus back in the text.
    func toggle(_ style: TextStyle) {
        switch style {
        case .bold: toggleEmphasis(.bold, actionName: "Bold")
        case .italic: toggleEmphasis(.italic, actionName: "Italic")
        case .list: toggleList()
        }
        focus()
    }

    /// List adds a bullet to each target line that is not a list line, or, when every one is, takes the list off: a
    /// bullet becomes a normal line, and a typed "• " or "– " marker is removed (as the raw Markdown editor did).
    private func toggleList() {
        let targets = listTargets()
        guard targets.allSatisfy(isListed) else {
            setBullet(true, lines: targets.filter { !isListed($0) }, actionName: "List")
            return
        }
        let selection = textView.selectedRange
        var removed: [NSRange] = []
        change("List") { storage in
            // Back to front, so the earlier lines' offsets stay right.
            for line in targets.reversed() {
                if isBullet(line) {
                    applyBullet(false, line: line, in: storage)
                } else if let length = literalMarkerLength(line) {
                    let marker = NSRange(location: line.location, length: length)
                    storage.deleteCharacters(in: marker)
                    removed.append(marker)
                }
            }
        }
        guard !removed.isEmpty else { return }
        func moved(_ offset: Int) -> Int {
            removed.reduce(offset) { result, marker in
                offset > marker.location ? result - min(offset - marker.location, marker.length) : result
            }
        }
        let lower = moved(selection.location)
        textView.selectedRange = NSRange(location: lower, length: max(moved(NSMaxRange(selection)) - lower, 0))
    }

    /// The selected lines that have text, or all of them (the cursor's line) when none has.
    private func listTargets() -> [NSRange] {
        let lines = selectedLines()
        let filled = lines.filter { !lineText($0).allSatisfy(\.isWhitespace) }
        return filled.isEmpty ? lines : filled
    }

    private func hasEmphasis(_ trait: RichStyle) -> Bool {
        guard let range = emphasisRange() else {
            return RichTextStorage.style(textView.typingAttributes).contains(trait)
        }
        let storage = textView.textStorage
        let string = storage.string as NSString
        var found = false
        var all = true
        storage.enumerateAttribute(.richStyle, in: range) { value, run, _ in
            // Spaces and newlines take no part.
            guard !string.substring(with: run).allSatisfy(\.isWhitespace) else { return }
            found = true
            if !RichStyle(rawValue: value as? Int ?? 0).contains(trait) { all = false }
        }
        return found && all
    }

    private func toggleEmphasis(_ trait: RichStyle, actionName: String) {
        guard let range = emphasisRange() else {
            // Between words: for what is typed next.
            var attributes = textView.typingAttributes
            var style = RichTextStorage.style(attributes)
            style.formSymmetricDifference(trait)
            attributes.merge(RichTextStorage.characterAttributes(style, traits: textView.traitCollection)) { $1 }
            textView.typingAttributes = attributes
            updateActiveStyles()
            return
        }
        let remove = hasEmphasis(trait)
        let traits = textView.traitCollection
        change(actionName) { storage in
            storage.enumerateAttribute(.richStyle, in: range) { value, run, _ in
                var style = RichStyle(rawValue: value as? Int ?? 0)
                if remove { style.subtract(trait) } else { style.formUnion(trait) }
                storage.addAttributes(RichTextStorage.characterAttributes(style, traits: traits), range: run)
            }
        }
    }

    /// The selection, else the word at the cursor; nil between words.
    private func emphasisRange() -> NSRange? {
        let selection = textView.selectedRange
        if selection.length > 0 { return selection }
        return wordRange(at: selection.location)
    }

    /// The word at or next to `location` (letters, digits and apostrophes).
    private func wordRange(at location: Int) -> NSRange? {
        let text = textView.textStorage.string
        guard location <= text.utf16.count,
            let caret = String.Index(text.utf16.index(text.utf16.startIndex, offsetBy: location), within: text)
        else { return nil }
        func isWord(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "'" || character == "’"
                || character.unicodeScalars.allSatisfy { $0.properties.generalCategory == .nonspacingMark }
        }
        var lower = caret
        while lower > text.startIndex {
            let previous = text.index(before: lower)
            guard isWord(text[previous]) else { break }
            lower = previous
        }
        var upper = caret
        while upper < text.endIndex, isWord(text[upper]) { upper = text.index(after: upper) }
        guard lower < upper else { return nil }
        return NSRange(lower..<upper, in: text)
    }

    // MARK: Bullets

    private func isBullet(_ line: NSRange) -> Bool {
        RichTextStorage.isBullet(textView.textStorage, at: line.location)
    }

    /// A bullet, or a normal line that starts with a typed "• " or "– " marker: List is on for it.
    private func isListed(_ line: NSRange) -> Bool {
        isBullet(line) || literalMarkerLength(line) != nil
    }

    /// The UTF-16 length of the typed "• " or "– " marker at the start of a normal line.
    private func literalMarkerLength(_ line: NSRange) -> Int? {
        let text = lineText(line)
        return RichMarkdown.literalListMarkers.first { text.hasPrefix($0) }.map { $0.utf16.count }
    }

    /// Puts the list on `lines` or takes it off.
    private func setBullet(_ bullet: Bool, lines: [NSRange], actionName: String) {
        change(actionName) { storage in
            for line in lines { applyBullet(bullet, line: line, in: storage) }
        }
    }

    /// The paragraph style of `line` with its newline (an empty line's style is on its newline).
    private func applyBullet(_ bullet: Bool, line: NSRange, in storage: NSTextStorage) {
        let length = min(line.length + 1, storage.length - line.location)
        storage.addAttribute(
            .paragraphStyle, value: RichTextStorage.paragraphStyle(bullet: bullet),
            range: NSRange(location: line.location, length: length))
    }

    /// Return on a bullet: on an empty bullet the list ends there (the line becomes a normal line); else a new bullet
    /// starts. Not the text view's own list handling: it adds a space to the new bullet, and on an empty bullet it only
    /// changes the typing attributes. Return on a normal line is the text view's own.
    private func insertNewline() -> Bool {
        guard textView.markedTextRange == nil, let range = textView.selectedTextRange else { return false }
        let selection = textView.selectedRange
        let line = lineRange(at: selection.location)
        guard isBullet(line) else { return false }
        if selection.length == 0, lineText(line).allSatisfy(\.isWhitespace) {
            setBullet(false, lines: [line], actionName: "List")
        } else {
            textView.replace(range, withText: "\n")
        }
        return true
    }

    /// Backspace at the very start of a bullet's text: the bullet goes, the text stays.
    private func removeBulletAtLineStart() -> Bool {
        let selection = textView.selectedRange
        guard selection.length == 0, textView.markedTextRange == nil else { return false }
        let line = lineRange(at: selection.location)
        guard selection.location == line.location, isBullet(line) else { return false }
        setBullet(false, lines: [line], actionName: "List")
        return true
    }

    // MARK: Dictation

    /// A finished dictated phrase at the cursor (`VoiceText.insertion`): on an empty bullet it becomes the bullet's
    /// text, on a bullet with text the next bullet after it; on a normal line it joins the line with one space (none
    /// after a space that is already there). An empty phrase adds nothing. Text that the keyboard still composes is
    /// committed first, so the line is read with it.
    func insertPhrase(_ phrase: String) {
        if textView.markedTextRange != nil { textView.unmarkText() }
        keepSelectionInText()
        let location = textView.selectedRange.location
        let line = lineRange(at: location)
        let inList = isBullet(line)
        let text = VoiceText.insertion(
            phrase, inList: inList, atLineStart: isAtLineStart(location, line: line),
            afterSpace: isAfterSpace(location, line: line))
        insertAtCursor(text, asBullet: inList)
    }

    /// Inserts `text` at the selection (in place of a selected text) through the text view, as typing does: the text
    /// view's undo step, the Markdown to `onEdit`, and the cursor after `text`. Each "\n" in `text` starts a new line:
    /// a bullet when `asBullet` (as Return on a bullet with text), else a normal line. At the start of a line's text
    /// with text right after the cursor, one space goes after `text`; the cursor stays before it, so the next phrase
    /// follows this one.
    func insertAtCursor(_ text: String, asBullet: Bool) {
        guard !text.isEmpty else { return }
        if textView.markedTextRange != nil { textView.unmarkText() }
        keepSelectionInText()
        let selection = textView.selectedRange
        guard let range = textView.selectedTextRange else { return }
        let line = lineRange(at: selection.location)
        let spaced = isAtLineStart(selection.location, line: line) && startsWord(at: NSMaxRange(selection), line: line)
        textView.replace(range, withText: spaced ? text + " " : text)
        let inserted = NSRange(location: selection.location, length: (text as NSString).length)
        setNewLines(in: inserted, bullet: asBullet)
        textView.selectedRange = NSRange(location: NSMaxRange(inserted), length: 0)
        textChanged()
        textView.scrollRangeToVisible(textView.selectedRange)
    }

    /// The lines that start after a newline in `range` become bullets or normal lines, in the same undo step.
    private func setNewLines(in range: NSRange, bullet: Bool) {
        let string = textView.textStorage.string as NSString
        var lines: [NSRange] = []
        for offset in range.location..<NSMaxRange(range) where string.character(at: offset) == RichTextStorage.newline {
            let next = lineRange(at: offset + 1)
            if isBullet(next) != bullet { lines.append(next) }
        }
        guard !lines.isEmpty else { return }
        setBullet(bullet, lines: lines, actionName: "Dictation")
    }

    /// Nothing but spaces before `location` on `line`: the cursor is at the start of the line's text.
    private func isAtLineStart(_ location: Int, line: NSRange) -> Bool {
        lineText(NSRange(location: line.location, length: location - line.location)).allSatisfy(\.isWhitespace)
    }

    /// A space right before `location` on `line`.
    private func isAfterSpace(_ location: Int, line: NSRange) -> Bool {
        guard location > line.location else { return false }
        return lineText(NSRange(location: location - 1, length: 1)).allSatisfy(\.isWhitespace)
    }

    /// A character that is not a space right after `location` on `line`.
    private func startsWord(at location: Int, line: NSRange) -> Bool {
        guard location < NSMaxRange(line) else { return false }
        return !lineText(NSRange(location: location, length: 1)).allSatisfy(\.isWhitespace)
    }

    // MARK: Lines

    /// The end of the text: the offset of the last newline, which is not text.
    private var textEnd: Int { max(textView.textStorage.length - 1, 0) }

    /// The line at `location`, without its newline.
    private func lineRange(at location: Int) -> NSRange {
        let string = textView.textStorage.string as NSString
        let location = min(max(location, 0), textEnd)
        var start = location
        while start > 0, string.character(at: start - 1) != RichTextStorage.newline { start -= 1 }
        var end = location
        while end < textEnd, string.character(at: end) != RichTextStorage.newline { end += 1 }
        return NSRange(location: start, length: end - start)
    }

    private func lineText(_ line: NSRange) -> String {
        (textView.textStorage.string as NSString).substring(with: line)
    }

    /// The lines the selection touches. A selection that ends at the start of a line leaves that line out.
    private func selectedLines() -> [NSRange] {
        let selection = textView.selectedRange
        let last = min(selection.length > 0 ? NSMaxRange(selection) - 1 : selection.location, textEnd)
        var lines = [lineRange(at: selection.location)]
        while let line = lines.last, NSMaxRange(line) + 1 <= last {
            lines.append(lineRange(at: NSMaxRange(line) + 1))
        }
        return lines
    }

    // MARK: Changes

    /// After an edit: the text keeps its last newline, and a changed Markdown goes to `onEdit`.
    private func textChanged() {
        let storage = textView.textStorage
        let string = storage.string as NSString
        if string.length == 0 || string.character(at: string.length - 1) != RichTextStorage.newline {
            var attributes = RichTextStorage.characterAttributes([], traits: textView.traitCollection)
            attributes[.paragraphStyle] = RichTextStorage.lineStyle
            storage.append(NSAttributedString(string: "\n", attributes: attributes))
        }
        updateActiveStyles()
        let new = RichMarkdown.markdown(from: RichTextStorage.lines(storage))
        guard new != markdown else { return }
        markdown = new
        onEdit?(new)
    }

    /// A change of styles (not typing) as one undo step.
    private func change(_ actionName: String, _ body: (NSTextStorage) -> Void) {
        let before = RichTextSnapshot(textView, actionName: actionName)
        let storage = textView.textStorage
        storage.beginEditing()
        body(storage)
        storage.endEditing()
        registerUndo(before)
        refreshTypingAttributes()
        textChanged()
    }

    private func registerUndo(_ snapshot: RichTextSnapshot) {
        guard let undoManager = textView.undoManager else { return }
        undoManager.registerUndo(withTarget: self, selector: #selector(restore(_:)), object: snapshot)
        undoManager.setActionName(snapshot.actionName)
    }

    /// Undo (and redo) of a change of styles: the text as it was, and the change the other way.
    @objc private func restore(_ snapshot: RichTextSnapshot) {
        let current = RichTextSnapshot(textView, actionName: snapshot.actionName)
        textView.textStorage.setAttributedString(snapshot.text)
        textView.selectedRange = snapshot.selection
        registerUndo(current)
        refreshTypingAttributes()
        textChanged()
    }

    // MARK: Selection and typing

    /// The cursor and a selection stay before the last newline.
    private func keepSelectionInText() {
        let selection = textView.selectedRange
        guard NSMaxRange(selection) > textEnd else { return }
        let location = min(selection.location, textEnd)
        textView.selectedRange = NSRange(location: location, length: textEnd - location)
    }

    /// What is typed takes the style of the character before the cursor in its line (else of the line's first
    /// character, its newline when it is empty) and always the line's paragraph style: text typed at the start of a
    /// normal line after a bullet stays normal.
    private func refreshTypingAttributes() {
        let storage = textView.textStorage
        guard storage.length > 0 else { return }
        let location = min(textView.selectedRange.location, textEnd)
        let line = lineRange(at: location)
        var attributes = storage.attributes(
            at: location > line.location ? location - 1 : line.location, effectiveRange: nil)
        attributes[.paragraphStyle] = storage.attribute(.paragraphStyle, at: line.location, effectiveRange: nil)
        textView.typingAttributes = attributes
    }

    /// The text size changed: the fonts follow (no edit).
    private func refreshFonts() {
        let storage = textView.textStorage
        let traits = textView.traitCollection
        storage.beginEditing()
        storage.enumerateAttribute(.richStyle, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            storage.addAttribute(
                .font, value: RichTextStorage.font(RichStyle(rawValue: value as? Int ?? 0), traits: traits), range: range)
        }
        storage.endEditing()
        refreshTypingAttributes()
    }

    private func updateActiveStyles() {
        let styles = Set(TextStyle.allCases.filter(isActive))
        if styles != activeStyles { activeStyles = styles }
    }
}

/// The text and selection before a change of styles, for undo.
final class RichTextSnapshot: NSObject {
    let text: NSAttributedString
    let selection: NSRange
    let actionName: String

    @MainActor
    init(_ view: UITextView, actionName: String) {
        text = NSAttributedString(attributedString: view.textStorage)
        selection = view.selectedRange
        self.actionName = actionName
    }
}

/// The rich text editor in SwiftUI. It loads `markdown` when it differs from what the text view shows, and hands each
/// edit to `onEdit`.
struct RichTextEditor: UIViewRepresentable {
    let controller: RichTextController
    let markdown: String
    let onEdit: (String) -> Void

    func makeUIView(context: Context) -> RichTextView {
        controller.onEdit = onEdit
        if !controller.hasLoaded || controller.markdown != markdown { controller.load(markdown) }
        return controller.textView
    }

    func updateUIView(_ view: RichTextView, context: Context) {
        controller.onEdit = onEdit
        if controller.markdown != markdown { controller.load(markdown) }
    }
}
