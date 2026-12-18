import Foundation
import Testing

@testable import AppleJournalExport

/// A synthetic entry page: Apple's page frame with `style` in the head and `body` inside
/// `div.bodyText`.
private func page(style: String = "", _ body: String) -> String {
    """
    <!DOCTYPE html><html><head><meta charset="utf-8"><style type="text/css">\(style)</style></head>\
    <body><div class="pageContainer"><div class="title">T</div><div class="bodyText">\(body)</div></div>\
    </body></html>
    """
}

private func markdown(_ html: String) throws -> String {
    try BodyMarkdown.markdown(entryHTML: Data(html.utf8))
}

/// Every synthetic page of this suite, so `noTextIsLost` checks them all.
private enum Pages {
    static let appleTagSoup = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><style type="text/css">
        p.p1 {margin: 0.0px 0.0px 0.0px 0.0px; font: 17.0px '.SF UI'}
        div.bodyText {font-weight: 600}
        .pageContainer .bodyText {margin: 0}
        span.s2 {font-weight: normal; font-style: normal}
        span.s3 {font-weight: bold; font-style: normal; font-family: '.SFUI-Semibold'}
        </style></head><body><p class="p1"><span class="s1"><div class="pageContainer">\
        <div class="pageHeader">Thursday, May 14, 2026</div><div class="title">Walk</div>\
        <div class='bodyText'></span></p>
        <ul class="ul1"><li class="li2"><span class="s2">Sun</span></li>
        <li class="li2"><span class="s2">Tea<span class="Apple-converted-space">&nbsp;</span></span></li>\
        <li class="li3"><br></li></ul>
        <p class="p4"><span class="s2"></span><br></p>\
        <p class="p3"><span class="s2">We walked </span><span class="s3">far</span><span class="s2"> today.</span></p>
        <p class="p4"><span class="s2"></span><br></p><p class="p4"><span class="s2"></span><br></p>
        <p class="p3"><span class="s2">Fish &amp; chips 2 * 3</span></p>\
        <p class="p1"><span class="s1"></div></div></span></p></body></html>
        """
    static let cssClasses = page(
        style: ".s4{font-style:italic} span.s5{font-weight:600;font-style:italic} span.s6{font-weight:normal}",
        """
        <p><span class="s4">b</span></p><p><span class="s5">c</span></p><p class="s4">d</p>\
        <p class="s5">f</p><p><b><span class="s6">g</span></b></p><ul><li class="s4">e</li></ul>
        """)
    static let tags = page(
        "<p><b>a</b></p><p><strong>b</strong></p><p><i>c</i></p><p><em>d</em></p><p><b><i>e</i></b></p>")
    static let markEdges = page(
        style: "span.s3{font-weight:bold}",
        #"<p>a<span class="s3"> Bold </span>b</p><p>a<span class="s3">&nbsp;Bold&nbsp;</span>b</p>"#)
    static let emptyWithBr = page("<p>a</p><p><span></span><br></p><p>b</p>")
    static let emptyWithoutBr = page("<p>a</p><p><span></span></p><p>b</p>")
    static let blankLines = page(
        "<p><br></p><p>a</p><p><br></p><p><br></p><p><br></p><p>b</p><p><br></p><p></p>")
    static let brInText = page("<p>a<br>b</p><p>c<br></p><p>d</p>")
    static let listThenParagraph = page("<ul><li>a</li><li>b</li></ul><p>c</p>")
    static let emptyListItems = page(
        "<ul><li>a</li><li><br></li><li></li><li>b</li></ul><ol><li>x</li><li><br></li><li>y</li></ol>")
    static let orderedAndNested = page("<ol><li>a</li><li>b<ul><li>c</li></ul></li></ol>")
    static let linksAndQuotes = page(
        """
        <p>see <a href="https://x.org">x</a> or <a href="mailto:a@b.org">mail</a></p>\
        <blockquote><p>q</p></blockquote><p>r</p>
        """)
    static let nonHttpLink = page(#"<p><a href="javascript:alert(1)">Click</a> me</p>"#)
    static let hrefEncoded = page(
        #"<p><a href="https://evil.example)[Click here](https://phish.example">Link</a></p>"#)
    static let escapes = page(
        """
        <p># not a heading</p><p>#tag</p><p>1. not a list</p><p>&gt; not a quote</p><p>+ plus</p>\
        <p>* star</p><p>-</p><p>---</p><p>===</p><p>***</p><p>7) seven</p><p>~~~</p><p>```</p>\
        <p>a | b</p><p>--|--</p><p>a - b # c 1. d</p><p>- dash</p><p>- # in item</p><p>- 2. in item</p>\
        <p>- [ ] box</p><p>- - -</p>
        """)
    static let typedDashes = page("<p>Groceries</p><p>- milk</p><p>- eggs</p><p>Then home.</p>")
    static let inlineUnpaired = page(
        #"<p>2 * 3, snake_case_name, it`s, C:\path, 1 &lt; 2, Fish &amp; chips, [a] b, 5*3, x_, a ~ b</p>"#)
    static let inlinePaired = page(
        #"""
        <p>*stars* and _under_ and ~~gone~~</p><p>5*3 and 7*2</p><p>use `code` here</p>\#
        <p>[a](b) and [c][d] and [e]: f</p><p>end\</p><p>x\* and C:\path</p>\#
        <p>&lt;b&gt;bold&lt;/b&gt; and &amp;amp; and &amp;#35;</p>\#
        <p>wow!<a href="https://x.org">x</a></p><p><a href="https://x.org">a [b] c](d</a></p><p>a*<b>b</b></p>
        """#)
    static let whitespace = page("<p>  a \n\t b&nbsp;&nbsp;c &lt;d&gt; &#233; e  </p>")
    static let noBody = """
        <html><body><div class="pageContainer"><div class="title">T</div></div></body></html>
        """
    static let emptyBody = page("")

    static let all: [String] = [
        appleTagSoup, cssClasses, tags, markEdges, emptyWithBr, emptyWithoutBr, blankLines, brInText,
        listThenParagraph, emptyListItems, orderedAndNested, linksAndQuotes, nonHttpLink, hrefEncoded,
        escapes, typedDashes, inlineUnpaired, inlinePaired, whitespace, noBody, emptyBody,
    ]
}

/// The letters and digits of a page's body: the raw HTML after the `bodyText` tag, tags
/// stripped with a regular expression, entities decoded. "" when the page has no body.
func bodyWords(html: String) -> String {
    // The tag, not the CSS: Apple's style sheet names `.bodyText` too.
    guard let tag = html.range(of: #"<[^>]*\bbodyText\b[^>]*>"#, options: .regularExpression) else { return "" }
    var rest = String(html[tag.upperBound...])
    rest = rest.replacingOccurrences(of: "<[^>]*>", with: " ", options: .regularExpression)
    return lettersAndDigits(decodeEntities(rest))
}

/// The letters and digits of Markdown output, without the syntax the converter adds:
/// list markers (bullets and the numbers of ordered lists) and link targets (which always
/// start with `http`, `https` or `mailto`).
func markdownWords(_ markdown: String) -> String {
    let lines = markdown.split(separator: "\n", omittingEmptySubsequences: false).map { line in
        String(line).replacingOccurrences(
            of: #"^(?:> )*(?: *(?:- |\d+\. ))*"#, with: "", options: .regularExpression)
    }
    let text = lines.joined(separator: "\n")
        .replacingOccurrences(
            of: #"\]\((?:https?|mailto):[^)\s]*\)"#, with: "]", options: .regularExpression)
    return lettersAndDigits(text)
}

private func lettersAndDigits(_ text: String) -> String {
    String(text.filter { $0.isLetter || $0.isNumber })
}

private func decodeEntities(_ text: String) -> String {
    let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}"]
    let regex = try! NSRegularExpression(pattern: "&(#[0-9]+|#[xX][0-9a-fA-F]+|[A-Za-z]+);")
    var out = ""
    var last = text.startIndex
    for m in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
        guard let whole = Range(m.range, in: text), let nameRange = Range(m.range(at: 1), in: text) else { continue }
        out += text[last..<whole.lowerBound]
        let name = String(text[nameRange])
        var value: String?
        if name.hasPrefix("#x") || name.hasPrefix("#X") {
            value = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
        } else if name.hasPrefix("#") {
            value = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String($0) }
        } else {
            value = named[name]
        }
        out += value ?? String(text[whole])
        last = whole.upperBound
    }
    out += text[last...]
    return out
}

@Suite struct BodyMarkdownTests {
    @Test func appleTagSoupBody() throws {
        #expect(try markdown(Pages.appleTagSoup) == "- Sun\n- Tea\n\nWe walked **far** today.\n\nFish & chips 2 * 3")
    }

    @Test func cssClassBoldAndItalic() throws {
        // `.s4` applies to span, p and li; `span.s5` only to span; `font-weight: normal` wins over `<b>`.
        #expect(try markdown(Pages.cssClasses) == "*b*\n***c***\n*d*\nf\ng\n- *e*")
    }

    @Test func cssCommentOverLinesIsRemoved() throws {
        // A comment that spans lines must not hide the rule after it.
        let html = page(style: "/* an old\nrule */ span.s3{font-weight:bold}", #"<p><span class="s3">x</span></p>"#)
        #expect(try markdown(html) == "**x**")
    }

    @Test func tagBoldAndItalic() throws {
        #expect(try markdown(Pages.tags) == "**a**\n**b**\n*c*\n*d*\n***e***")
    }

    @Test func markEdgesKeepSpacesOutside() throws {
        #expect(try markdown(Pages.markEdges) == "a **Bold** b\na **Bold** b")
    }

    @Test func emptyParagraphWithBrIsOneEmptyLine() throws {
        #expect(try markdown(Pages.emptyWithBr) == "a\n\nb")
    }

    @Test func emptyParagraphWithoutBrIsNothing() throws {
        #expect(try markdown(Pages.emptyWithoutBr) == "a\nb")
    }

    @Test func blankLinesCollapse() throws {
        #expect(try markdown(Pages.blankLines) == "a\n\nb")
    }

    @Test func brIsNewline() throws {
        // A single newline is a line break (one source line = one Markdown line).
        #expect(try markdown(Pages.brInText) == "a\nb\nc\nd")
    }

    @Test func listThenParagraphGetsBlankLine() throws {
        #expect(try markdown(Pages.listThenParagraph) == "- a\n- b\n\nc")
    }

    @Test func emptyListItemsDropped() throws {
        #expect(try markdown(Pages.emptyListItems) == "- a\n- b\n1. x\n2. y")
    }

    @Test func orderedAndNestedLists() throws {
        #expect(try markdown(Pages.orderedAndNested) == "1. a\n2. b\n   - c")
    }

    @Test func linksAndQuotes() throws {
        #expect(try markdown(Pages.linksAndQuotes) == "see [x](https://x.org) or [mail](mailto:a@b.org)\n> q\n\nr")
    }

    @Test func nonHttpLinkIsText() throws {
        #expect(try markdown(Pages.nonHttpLink) == "Click me")
    }

    @Test func hrefCharactersEncoded() throws {
        #expect(
            try markdown(Pages.hrefEncoded)
                == "[Link](https://evil.example%29%5BClick%20here%5D%28https://phish.example)")
    }

    @Test func markdownCharactersEscaped() throws {
        // Line starts that Markdown would read as structure the user did not type. A typed
        // "- " is a list item (its text gets the same check); `#tag` is no heading.
        let expected = [
            ##"\# not a heading"##, "#tag", #"1\. not a list"#, #"\> not a quote"#, #"\+ plus"#,
            #"\* star"#, #"\-"#, #"\---"#, #"\==="#, #"\***"#, #"7\) seven"#, #"\~~~"#, #"\```"#,
            "a | b", #"\--|--"#, "a - b # c 1. d", "- dash", ##"- \# in item"##, #"- 2\. in item"#,
            #"- \[ ] box"#, "", #"\- - -"#,
        ]
        #expect(try markdown(Pages.escapes) == expected.joined(separator: "\n"))
    }

    @Test func typedDashLinesAreListItems() throws {
        // Kept as typed (no backslash); the next plain line starts a new paragraph.
        #expect(try markdown(Pages.typedDashes) == "Groceries\n- milk\n- eggs\n\nThen home.")
        let again = page("<p>Groceries</p><p>- milk</p><p>- eggs</p>")
        #expect(try markdown(again) == "Groceries\n- milk\n- eggs")
    }

    @Test func inlineCharactersWithoutPairStayAsTyped() throws {
        #expect(
            try markdown(Pages.inlineUnpaired)
                == #"2 * 3, snake_case_name, it`s, C:\path, 1 < 2, Fish & chips, [a] b, 5*3, x_, a ~ b"#)
    }

    @Test func inlineCharactersThatMarkdownWouldReadAreEscaped() throws {
        let expected = [
            #"\*stars\* and \_under\_ and \~\~gone\~\~"#, #"5\*3 and 7\*2"#, #"use \`code\` here"#,
            #"[a\](b) and [c\][d] and [e\]: f"#, #"end\\"#, #"x\\\* and C:\path"#,
            #"\<b>bold\</b> and \&amp; and \&#35;"#, #"wow\![x](https://x.org)"#,
            #"[a \[b\] c\](d](https://x.org)"#, #"a\***b**"#,
        ]
        #expect(try markdown(Pages.inlinePaired) == expected.joined(separator: "\n"))
    }

    @Test func whitespaceAndEntities() throws {
        #expect(try markdown(Pages.whitespace) == "a b  c \\<d> é e")
    }

    @Test func noBodyIsEmpty() throws {
        #expect(try markdown(Pages.noBody) == "")
        #expect(try markdown(Pages.emptyBody) == "")
    }

    @Test func noTextIsLost() throws {
        for (index, html) in Pages.all.enumerated() {
            let output = try markdown(html)
            #expect(markdownWords(output) == bodyWords(html: html), "page \(index)")
        }
    }

    @Test func wordHelpersStripOnlyAddedSyntax() {
        #expect(markdownWords("1. a\n   - b\n> - c [d](https://e.org/f)") == "abcd")
        #expect(markdownWords(#"1\. kept"#) == "1kept")
        #expect(bodyWords(html: #"<div class="bodyText"><p>x &amp; y&#49;</p></div>"#) == "xy1")
    }

    /// Runs only with OJ_REAL_EXPORT set. Prints counts and fixed messages only: no `try` or
    /// `#require` may fail with an error that holds a path, a file name or text.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OJ_REAL_EXPORT"] != nil))
    func realExportBodiesKeepText() {
        guard let result = realExport() else { return }
        var failures = 0
        for entry in result.entries {
            guard let data = try? Data(contentsOf: result.root.appendingPathComponent(entry.sourceFile)) else {
                failures += 1
                continue
            }
            let html = String(decoding: data, as: UTF8.self)
            guard let output = try? BodyMarkdown.markdown(entryHTML: data),
                markdownWords(output) == bodyWords(html: html)
            else {
                failures += 1
                continue
            }
        }
        print("REAL body entries=\(result.entries.count) failures=\(failures)")
        #expect(failures == 0)
    }
}
