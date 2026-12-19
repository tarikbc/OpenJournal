import Foundation
import Testing
@testable import OpenJournal

/// The editor's text model and its Markdown: bullets (`- ` written; `* `, `+ ` read), `**bold**`, `*italic*` and
/// `***both***`. Everything else stays as literal characters (also "• " and "– " at a line start), and no character is
/// ever lost.
struct RichMarkdownTests {
    static func roundTrip(_ markdown: String) -> String {
        RichMarkdown.markdown(from: RichMarkdown.lines(from: markdown))
    }

    /// What the editor writes for `markdown`: the same text, with `- ` for every bullet.
    static func written(_ markdown: String) -> String {
        // Lines end at each "\n", also the one of a "\r\n" pair (as in the text view).
        markdown.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { scalars in
            let line = String(Substring(scalars))
            for marker in RichMarkdown.readMarkers where line.hasPrefix(marker) {
                return "- " + line.dropFirst(marker.count)
            }
            return line
        }.joined(separator: "\n")
    }

    static func isPlain(_ lines: [RichLine]) -> Bool {
        lines.allSatisfy { $0.runs.allSatisfy { $0.style.isEmpty } }
    }

    @Test func supportedFormsRoundTripUnchanged() {
        let samples = [
            "", "Cold and bright", "- Gym", "- ", "- Gym\n- Work\n- ",
            "Topics:\n- **Gym** at 7\n- a *slow* run\n- ***both*** here",
            "**bold** *italic* ***both***", "**a***b*", "*a***b**", "**a*****b***", "***a*****b**", "***a****b*",
            "*a****b***", "**a***b***c**", "intra**word**s and in*ner*most", "First line\n\nThird line\n", "\n\n",
            "- one\nnot a bullet\n- two", "(**bold**), *it*!", "Oi 👋 **você** *coração*", "**a\\*b**", "*a\\\\*",
        ]
        for sample in samples {
            #expect(Self.roundTrip(sample) == sample, "\(sample.debugDescription)")
        }
    }

    @Test func bulletsAndStylesInTheModel() {
        let lines = RichMarkdown.lines(from: "Topics:\n- **Gym** at 7\n* a *slow* run\n- \n* ***both***\n+ x")
        #expect(
            lines == [
                RichLine(isBullet: false, runs: [RichRun("Topics:")]),
                RichLine(isBullet: true, runs: [RichRun("Gym", .bold), RichRun(" at 7")]),
                RichLine(isBullet: true, runs: [RichRun("a "), RichRun("slow", .italic), RichRun(" run")]),
                RichLine(isBullet: true, runs: []),
                RichLine(isBullet: true, runs: [RichRun("both", [.bold, .italic])]),
                RichLine(isBullet: true, runs: [RichRun("x")]),
            ])
        // The other Markdown markers open as bullets and are written as "- ".
        #expect(Self.roundTrip("* a\n+ b\n- c") == "- a\n- b\n- c")
        // Styles next to each other.
        #expect(RichMarkdown.lines(from: "**a***b*")[0].runs == [RichRun("a", .bold), RichRun("b", .italic)])
        #expect(RichMarkdown.lines(from: "*a***b**")[0].runs == [RichRun("a", .italic), RichRun("b", .bold)])
        #expect(
            RichMarkdown.lines(from: "**a*****b***")[0].runs == [RichRun("a", .bold), RichRun("b", [.bold, .italic])])
        // Inside a word, and an escaped star inside bold.
        #expect(
            RichMarkdown.lines(from: "in*ner*most")[0].runs == [RichRun("in"), RichRun("ner", .italic), RichRun("most")])
        #expect(RichMarkdown.lines(from: "**a\\*b**")[0].runs == [RichRun("a\\*b", .bold)])
    }

    @Test func unsupportedMarkdownStaysLiteral() {
        let samples = [
            "_under_ and __double__", "# Not a title", "a * b * c", "**open", "close**", "*", "**", "***", "****x****",
            "[link](https://example.com/a%20b)", "`code` and ``more``", "\\*not italic\\*", "1\\. kept", "\\- not a list",
            "> a quote", "1. numbered", "  - indented", "-no space", "*\tx*", "** spaced **", "* * *", "~~strike~~",
            "<b>html</b>", "a**b", "***a* b**", "3 * 4 = 12", "-", "–", "•", "+", "*a\\*", "\\",
            "– Vamos? – perguntou ela.", "• feito à mão", "– ", "• ", "–– x", "•x",
        ]
        for sample in samples {
            let lines = RichMarkdown.lines(from: sample)
            #expect(Self.isPlain(lines), "\(sample.debugDescription)")
            #expect(RichMarkdown.markdown(from: lines) == Self.written(sample), "\(sample.debugDescription)")
        }
        // Nested emphasis is not supported: what is not read stays as characters.
        #expect(Self.roundTrip("*a **b** c*") == "*a **b** c*")
        #expect(Self.roundTrip("**a *b* c**") == "**a *b* c**")
    }

    /// The shapes `openjournal-migrate` writes for Apple Journal entries.
    @Test func importedShapesKeepEveryCharacter() {
        let body = """
            Grateful for:
            - a morning with no plans
            - Ana laughing at the **pastel** line

            > Quoted *words*
            1\\. kept as text
            - - first of a nested list
              - nested item
            \\- not a list
            **bold** *italic* ***both*** **a***b*
            [a link](https://example.com/a%20b) word\\_with\\_underscores \\*stars\\* \\[x\\]
            * star list item
            • bullet typed by hand
            – fala, disse ela
            Price: 3*4 = 12 and 5*6 \\ path_name # not a title
            """
        let lines = RichMarkdown.lines(from: body)
        #expect(RichMarkdown.markdown(from: lines) == Self.written(body))
        // "• " and "– " lines are text.
        #expect(lines.filter(\.isBullet).count == 4)
        #expect(lines[2].runs == [RichRun("Ana laughing at the "), RichRun("pastel", .bold), RichRun(" line")])
        // A second pass changes nothing.
        #expect(RichMarkdown.lines(from: RichMarkdown.markdown(from: lines)) == lines)
    }

    @Test func randomTextNeverLosesACharacter() {
        var generator = SplitMix64(seed: 0x0E1)
        let alphabet: [Character] = [
            "a", "b", "Z", "7", " ", " ", "*", "*", "*", "-", "+", "•", "–", "\n", "_", "#", "\\", "[", "]", "(", ")",
            "`", ".", ",", "é", "👋", "\t", ">", "\u{00A0}", "\r",
        ]
        var failures: [String] = []
        for _ in 0..<5000 {
            let length = Int.random(in: 0...24, using: &generator)
            let sample = String((0..<length).map { _ in alphabet.randomElement(using: &generator)! })
            let lines = RichMarkdown.lines(from: sample)
            let markdown = RichMarkdown.markdown(from: lines)
            if markdown != Self.written(sample) || RichMarkdown.lines(from: markdown) != lines {
                failures.append(sample)
            }
        }
        #expect(failures.isEmpty, "\(failures.prefix(5).map(\.debugDescription))")
    }

    /// Text styled in the editor comes back the same from its Markdown.
    @Test func editorTextRoundTripsThroughMarkdown() {
        var generator = SplitMix64(seed: 7)
        let styledWords = ["Gym", "run", "Ana", "você", "7", "café", "x"]
        let plainWords = ["and", "👋", "(", ")", ",", ".", "B2", "so-so", "it's"]
        let styles: [RichStyle] = [[], .bold, .italic, [.bold, .italic]]
        var failures: [[RichLine]] = []
        for _ in 0..<3000 {
            var lines: [RichLine] = []
            for _ in 0..<Int.random(in: 1...4, using: &generator) {
                var runs: [RichRun] = []
                for _ in 0..<Int.random(in: 0...4, using: &generator) {
                    let style = styles.randomElement(using: &generator)!
                    let words = style.isEmpty ? plainWords + styledWords : styledWords
                    let count = Int.random(in: 1...3, using: &generator)
                    var text = (0..<count).map { _ in words.randomElement(using: &generator)! }.joined(separator: " ")
                    if style.isEmpty, Bool.random(using: &generator) { text = " " + text + " " }
                    runs.append(RichRun(text, style))
                }
                lines.append(RichLine(isBullet: Bool.random(using: &generator), runs: runs))
            }
            let expected = lines.map(Self.merged)
            if RichMarkdown.lines(from: RichMarkdown.markdown(from: lines)) != expected { failures.append(lines) }
        }
        #expect(failures.isEmpty, "\(failures.prefix(3))")
    }

    static func merged(_ line: RichLine) -> RichLine {
        var runs: [RichRun] = []
        for run in line.runs where !run.text.isEmpty {
            if let last = runs.last, last.style == run.style {
                runs[runs.count - 1].text += run.text
            } else {
                runs.append(run)
            }
        }
        return RichLine(isBullet: line.isBullet, runs: runs)
    }

    /// A dialogue dash in Portuguese ("– ") and a typed bullet character ("• ") start a normal line, and an edit
    /// elsewhere in the entry writes them back unchanged.
    @Test func dialogueDashesAndTypedBulletsStayText() {
        let body = "– Vamos? – perguntou ela.\n– Vamos.\n• feito à mão\n* Gym"
        var lines = RichMarkdown.lines(from: body)
        #expect(lines.map(\.isBullet) == [false, false, false, true])
        #expect(lines[0].runs == [RichRun("– Vamos? – perguntou ela.")])
        #expect(lines[2].runs == [RichRun("• feito à mão")])
        lines[3].runs.append(RichRun(" at 7"))
        #expect(RichMarkdown.markdown(from: lines) == "– Vamos? – perguntou ela.\n– Vamos.\n• feito à mão\n- Gym at 7")
    }

    @Test func spacesAtTheEdgesOfAStyleStayOutsideTheMarks() {
        let line = RichLine(
            isBullet: true, runs: [RichRun("Gym "), RichRun(" at 7 ", .bold), RichRun("then"), RichRun("  ", .italic)])
        #expect(RichMarkdown.markdown(from: [line]) == "- Gym  **at 7** then  ")
    }

    @Test func onlyEmptyBulletsIsBlank() {
        for blank in ["", "- ", "- \n- ", "+ ", "* \n  \n- \t", "\n\n"] {
            #expect(RichMarkdown.isBlank(blank), "\(blank.debugDescription)")
        }
        for text in ["- a", "-", "*", "**", "Gym", "- \n- x", "_", "• ", "– "] {
            #expect(!RichMarkdown.isBlank(text), "\(text.debugDescription)")
        }
    }

    @Test func emptyBulletsAtTheEndAreDropped() {
        #expect(RichMarkdown.droppingTrailingEmptyBullets("- Gym\n- ") == "- Gym")
        #expect(RichMarkdown.droppingTrailingEmptyBullets("- Gym\n- \n-  ") == "- Gym")
        #expect(RichMarkdown.droppingTrailingEmptyBullets("- ") == "")
        // Only empty bullets at the end go: a normal empty line, a bullet with text and earlier ones stay.
        #expect(RichMarkdown.droppingTrailingEmptyBullets("Gym\n") == "Gym\n")
        #expect(RichMarkdown.droppingTrailingEmptyBullets("- \n- Gym") == "- \n- Gym")
        #expect(RichMarkdown.droppingTrailingEmptyBullets("* x\n* ") == "* x")
    }

    /// A prompt from the "Your day" card goes at the end as a plain line, with an empty line under it for the answer.
    /// Blank lines at the end (spaces, empty lines, empty bullets) go first.
    @Test func appendingPrompt() {
        #expect(RichMarkdown.appendingPrompt("How?", to: "- ") == "How?\n")
        #expect(RichMarkdown.appendingPrompt("How?", to: "- Gym\n- ") == "- Gym\nHow?\n")
        #expect(RichMarkdown.appendingPrompt("How?", to: "Text\n\n") == "Text\nHow?\n")
        #expect(RichMarkdown.appendingPrompt("A\nB", to: "") == "A B\n")
        #expect(RichMarkdown.appendingPrompt("How?", to: "Text\n  \n* \n-  ") == "Text\nHow?\n")
        // A line that only looks empty stays.
        #expect(RichMarkdown.appendingPrompt("How?", to: "Text\n• ") == "Text\n• \nHow?\n")
    }

    /// A workout or an event from the card goes at the end as a bullet, with a new empty bullet under it.
    @Test func appendingBullet() {
        #expect(RichMarkdown.appendingBullet("Running 5.2 km", to: "- ") == "- Running 5.2 km\n- ")
        #expect(RichMarkdown.appendingBullet("Dentist", to: "- Gym\n- ") == "- Gym\n- Dentist\n- ")
        #expect(RichMarkdown.appendingBullet("Dentist", to: "How?\n") == "How?\n- Dentist\n- ")
        #expect(RichMarkdown.appendingBullet("Lunch\nwith  Ana", to: "") == "- Lunch with Ana\n- ")
    }
}

/// A seeded random generator, so a failing sample can be found again.
struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
