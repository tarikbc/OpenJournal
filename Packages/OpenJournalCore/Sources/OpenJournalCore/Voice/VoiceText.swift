import Foundation

/// Where a dictated phrase goes in the entry's Markdown.
public enum VoiceText {
    /// The text to insert at the cursor for one finished phrase. The phrase is trimmed and made one line (each run of
    /// spaces, tabs and line breaks becomes one space); an empty phrase gives "".
    ///
    /// `atLineStart` is true when the cursor is at the start of the line's text: nothing before it on the line (in a
    /// list, nothing after the bullet's "- "). `afterSpace` is true when the character before the cursor is a space.
    /// - In a list (`inList`): at the start of the line's text (an empty bullet), the phrase; else "\n" + the phrase
    ///   (the rich editor turns the new line into a new bullet after the cursor's bullet).
    /// - Outside a list: at the start of the line's text or after a space, the phrase (never two spaces); else one
    ///   space, then the phrase.
    public static func insertion(_ phrase: String, inList: Bool, atLineStart: Bool, afterSpace: Bool = false)
        -> String
    {
        let line = oneLine(phrase)
        guard !line.isEmpty else { return "" }
        if atLineStart { return line }
        if inList { return "\n" + line }
        return afterSpace ? line : " " + line
    }

    /// The words of `text` with one space between them.
    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }
}
