import Foundation

/// Where a dictated phrase goes in the entry's Markdown.
public enum VoiceText {
    /// The text to insert at the cursor for one finished phrase. The phrase is trimmed and made one line (each run of
    /// spaces, tabs and line breaks becomes one space); an empty phrase gives "".
    ///
    /// - In a list (`inList`): when the cursor's bullet already has text, "\n" + the phrase (the rich editor turns
    ///   the new line into a new bullet after the cursor's bullet); at the start of an empty bullet, the phrase.
    /// - Outside a list: the phrase after one space, or without the space at the start of a line.
    public static func insertion(_ phrase: String, inList: Bool, atLineStart: Bool) -> String {
        let line = oneLine(phrase)
        guard !line.isEmpty else { return "" }
        if atLineStart { return line }
        return (inList ? "\n" : " ") + line
    }

    /// The words of `text` with one space between them.
    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }
}
