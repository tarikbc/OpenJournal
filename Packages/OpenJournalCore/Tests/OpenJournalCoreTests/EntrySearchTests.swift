import Foundation
import Testing

@testable import OpenJournalCore

/// Search over decrypted entries in memory: every word must match, case and accents are ignored, the query and the
/// text are normalized the same way, and the marks are ranges of the exact string that is shown.
struct EntrySearchTests {
    private func entry(
        _ day: String = "2026-12-18", title: String? = nil, body: String = "", media: Int = 0, places: [Place] = [],
        id: UUID = UUID()
    ) -> Entry {
        let photos = (0..<media).map { MediaRef(link: .immich(assetId: "asset-\($0)"), type: .photo) }
        return Entry(
            id: id, day: day, timeZone: "America/Sao_Paulo", createdAt: Date(timeIntervalSince1970: 1_797_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_797_000_000), title: title, body: body, media: photos,
            places: places)
    }

    private func place(_ name: String, address: String? = nil) -> Place {
        Place(name: name, address: address, latitude: -23.58, longitude: -46.65, source: .search)
    }

    /// The marked substrings, in order.
    private func marked(_ text: HighlightedText?) -> [String] {
        guard let text else { return [] }
        return text.marks.map { String(text.text[$0]) }
    }

    private func hits(_ results: SearchResults) -> [SearchHit] {
        results.months.flatMap(\.hits)
    }

    /// Each mark is a range of the shown string itself: inside it, on character boundaries, sorted, apart.
    private func expectValidMarks(_ shown: HighlightedText, sourceLocation: SourceLocation = #_sourceLocation) {
        let text = shown.text
        var previous = text.startIndex
        for mark in shown.marks {
            #expect(mark.lowerBound >= previous && mark.upperBound <= text.endIndex, sourceLocation: sourceLocation)
            #expect(!mark.isEmpty, sourceLocation: sourceLocation)
            // On character boundaries: the index is the same after a round trip through character offsets.
            let lower = text.distance(from: text.startIndex, to: mark.lowerBound)
            let upper = text.distance(from: text.startIndex, to: mark.upperBound)
            #expect(text.index(text.startIndex, offsetBy: lower) == mark.lowerBound, sourceLocation: sourceLocation)
            #expect(text.index(text.startIndex, offsetBy: upper) == mark.upperBound, sourceLocation: sourceLocation)
            previous = mark.upperBound
        }
    }

    // MARK: The brief

    @Test func accentsAndCaseIgnored() {
        let r = EntrySearch.search("CORACAO", in: [entry(body: "Fomos à praia, coração cheio.")], filter: .init())
        #expect(hits(r).count == 1)
        #expect(marked(r.months[0].hits[0].snippet) == ["coração"])
        // The other way round too: an accent in the query finds the word written without it.
        let back = EntrySearch.search("coração", in: [entry(body: "sem acento: coracao")], filter: .init())
        #expect(marked(hits(back).first?.snippet) == ["coracao"])
    }

    @Test func everyWordMustMatch() {
        let a = entry(title: "Praia", body: "muito sol")
        let b = entry(body: "praia")
        let r = EntrySearch.search("praia sol", in: [a, b], filter: .init())
        #expect(hits(r).map(\.id) == [a.id])
        #expect(marked(hits(r)[0].title) == ["Praia"])
        #expect(marked(hits(r)[0].snippet) == ["sol"])
    }

    @Test func placeNamesMatch() {
        let park = entry(body: "Corrida longa.", places: [place("Ibirapuera", address: "Vila Mariana, São Paulo")])
        let other = entry(body: "Nada aqui.")
        let r = EntrySearch.search("ibira", in: [park, other], filter: .init())
        #expect(hits(r).map(\.id) == [park.id])
        #expect(hits(r)[0].placeNames == ["Ibirapuera"])
        #expect(r.places == [PlaceMatch(name: "Ibirapuera", entryCount: 1)])
        // The address counts for the entry, but only names make the "Places" list.
        let byAddress = EntrySearch.search("mariana", in: [park, other], filter: .init())
        #expect(hits(byAddress).map(\.id) == [park.id])
        #expect(byAddress.places.isEmpty)
    }

    @Test func filtersAndYears() {
        let photo2025 = entry("2025-03-02", body: "praia", media: 2)
        let plain2025 = entry("2025-07-09", body: "praia")
        let photo2026 = entry("2026-01-05", body: "praia", media: 1)
        let place2024 = entry("2024-11-30", body: "praia", places: [place("Ubatuba")])
        let all = [photo2026, plain2025, photo2025, place2024]
        let withPhotos = EntrySearch.search("praia", in: all, filter: .init(withPhotos: true))
        #expect(hits(withPhotos).map(\.id) == [photo2026.id, photo2025.id])
        let year = EntrySearch.search("praia", in: all, filter: .init(year: 2025))
        #expect(hits(year).map(\.id) == [plain2025.id, photo2025.id])
        let places = EntrySearch.search("praia", in: all, filter: .init(withPlaces: true))
        #expect(hits(places).map(\.id) == [place2024.id])
        // Filters add up.
        let both = EntrySearch.search("praia", in: all, filter: .init(withPhotos: true, year: 2026))
        #expect(hits(both).map(\.id) == [photo2026.id])
        #expect(EntrySearch.years(in: all) == [2026, 2025, 2024])
        #expect(EntrySearch.years(in: []) == [])
        #expect(SearchFilter().isEmpty && !SearchFilter(year: 2025).isEmpty && !SearchFilter(withPlaces: true).isEmpty)
    }

    @Test func emptyQueryWithFilterBrowses() {
        let withPlace = entry("2026-12-02", body: "um", places: [place("Pinheiros market")])
        let without = entry("2026-12-01", body: "dois")
        let r = EntrySearch.search("", in: [withPlace, without], filter: .init(withPlaces: true))
        #expect(hits(r).map(\.id) == [withPlace.id])
        #expect(hits(r)[0].snippet == HighlightedText(text: "um", marks: []))
        // Spaces only are an empty query.
        #expect(EntrySearch.search("  \n ", in: [withPlace, without], filter: .init(year: 2026)).months.count == 1)
        #expect(EntrySearch.search("", in: [withPlace, without], filter: .init()) == .empty)
        #expect(EntrySearch.search("   ", in: [withPlace, without], filter: .init()).isEmpty)
    }

    @Test func groupedByMonthNewestFirst() {
        let dec2 = entry("2026-12-02", body: "praia dois")
        let dec1 = entry("2026-12-01", body: "praia um")
        let nov = entry("2026-11-20", body: "praia novembro")
        let dec9 = entry("2026-12-09", body: "praia nove")
        // Not in order on purpose: months come newest first; hits keep the input order inside a month.
        let r = EntrySearch.search("praia", in: [dec2, nov, dec1, dec9], filter: .init())
        #expect(r.months.map(\.month) == ["2026-12", "2026-11"])
        #expect(r.months[0].hits.map(\.id) == [dec2.id, dec1.id, dec9.id])
        #expect(r.months[1].hits.map(\.id) == [nov.id])
        #expect(r.months[0].hits[0].day == "2026-12-02")
    }

    @Test func snippetAroundFirstMatch() {
        let before = String(repeating: "palavra ", count: 50)  // 400 characters
        let body = before + "achado\n" + String(repeating: "depois ", count: 30)
        let r = EntrySearch.search("achado", in: [entry(body: body)], filter: .init())
        let snippet = hits(r)[0].snippet
        #expect(snippet.text.count <= 162)
        #expect(snippet.text.hasPrefix("…") && snippet.text.hasSuffix("…"))
        #expect(marked(snippet) == ["achado"])
        #expect(!snippet.text.contains("\n"))
        // It starts at a word: "…palavra", never "…lavra".
        #expect(snippet.text.dropFirst().hasPrefix("palavra "))
        // About 40 characters before the match.
        let lead = snippet.text.distance(from: snippet.text.startIndex, to: snippet.marks[0].lowerBound)
        #expect((40...72).contains(lead))
        expectValidMarks(snippet)

        // No match in the text (the title matched): the first 160 characters.
        let titled = EntrySearch.search("titulo", in: [entry(title: "Titulo", body: body)], filter: .init())
        let start = hits(titled)[0].snippet
        #expect(start.text.hasPrefix("palavra palavra") && start.text.hasSuffix("…") && start.text.count <= 161)
        #expect(start.marks.isEmpty)
        // A short text is shown whole, without "…".
        let short = EntrySearch.search("sol", in: [entry(body: "Dia de sol.\nBom.")], filter: .init())
        #expect(hits(short)[0].snippet.text == "Dia de sol. Bom.")
    }

    @Test func titleMarks() {
        let r = EntrySearch.search("praia", in: [entry(title: "Dia de praia", body: "")], filter: .init())
        #expect(marked(hits(r)[0].title) == ["praia"])
        // Every occurrence of every word.
        let many = EntrySearch.search("de dia", in: [entry(title: "Dia de praia, dia de sol")], filter: .init())
        #expect(marked(hits(many)[0].title) == ["Dia", "de", "dia", "de"])
        // An entry with no title (or only spaces) has none.
        let untitled = EntrySearch.search("praia", in: [entry(title: "  ", body: "praia")], filter: .init())
        #expect(hits(untitled)[0].title == nil)
    }

    @Test func plainStripsMarkdown() {
        #expect(EntrySearch.plain("# Title\n**Bold** and _it_\n- item\n> quote") == "Title\nBold and it\nitem\nquote")
        #expect(EntrySearch.plain("### Deep\n* star item\n+ plus item\n  - nested\n> - quoted item") ==
            "Deep\nstar item\nplus item\nnested\nquoted item")
        #expect(EntrySearch.plain("*one* and __two__ and (**three**)") == "one and two and (three)")
    }

    // MARK: R8: `_` and `*`, mark ranges

    /// `_` and `*` that are not Markdown stay in the text, and a query with them finds them.
    @Test func underscoreAndStarQueries() {
        #expect(EntrySearch.plain("snake_case and 5 * 3 and a_b_c") == "snake_case and 5 * 3 and a_b_c")
        let body = "Renamed my_file_name today. Math: 5 * 3 = 15. The **bold** word and _soft_ one."
        let note = entry(body: body)
        func snippet(_ query: String) -> [String] {
            marked(hits(EntrySearch.search(query, in: [note], filter: .init())).first?.snippet)
        }
        #expect(snippet("my_file_name") == ["my_file_name"])
        #expect(snippet("file_name") == ["file_name"])
        #expect(snippet("*") == ["*"])
        // Markdown in the query is read the same way as in the text.
        #expect(snippet("**bold**") == ["bold"])
        #expect(snippet("_soft_") == ["soft"])
        #expect(snippet("bold*") == ["bold"])
        // A title is plain text: its `_` are found as typed.
        let title = EntrySearch.search(
            "notes_2026", in: [entry(title: "Trip notes_2026", body: "")], filter: .init())
        #expect(marked(hits(title).first?.title) == ["notes_2026"])
    }

    /// Marks index the shown string: after a cut ("…"), after many accented letters and emoji, and in text that is
    /// not precomposed.
    @Test func marksAreRangesOfTheShownText() {
        let accents = String(repeating: "ação ", count: 90)  // 450 characters, 90 of them "ç" and 90 "ã"
        let body = accents + "Coração feliz no fim"
        let r = EntrySearch.search("coracao fim", in: [entry(body: body)], filter: .init())
        let snippet = hits(r)[0].snippet
        #expect(snippet.text.hasPrefix("…"))
        #expect(marked(snippet) == ["Coração", "fim"])
        expectValidMarks(snippet)

        let title = "🇧🇷 Café 👨‍👩‍👧 e coração"
        let t = EntrySearch.search("CAFE coracao", in: [entry(title: title)], filter: .init())
        let shown = hits(t)[0].title
        #expect(shown?.text == title)
        #expect(marked(shown) == ["Café", "coração"])
        if let shown { expectValidMarks(shown) }

        // Decomposed "é" (e + combining accent) in the text, precomposed in the query.
        let decomposed = "Um cafe\u{301} quente"
        let d = EntrySearch.search("café", in: [entry(body: decomposed)], filter: .init())
        let mark = hits(d)[0].snippet
        #expect(mark.text.unicodeScalars.count == decomposed.unicodeScalars.count)
        #expect(marked(mark) == ["cafe\u{301}"])
        expectValidMarks(mark)
    }

    /// Words that overlap or touch give one mark.
    @Test func overlappingMarksMerge() {
        let r = EntrySearch.search("pra praia aia", in: [entry(title: "Na praia", body: "praia")], filter: .init())
        #expect(marked(hits(r)[0].title) == ["praia"])
        #expect(hits(r)[0].title?.marks.count == 1)
    }

    @Test func placesSortedByCountThenName() {
        let a = entry(body: "um", places: [place("Parque Ibirapuera"), place("parque ibirapuera")])
        let b = entry(body: "dois", places: [place("PARQUE IBIRAPUERA")])
        let c = entry(body: "três", places: [place("Parque Augusta")])
        let d = entry(body: "quatro", places: [place("Parque Água Branca")], id: UUID())
        let r = EntrySearch.search("parque", in: [a, b, c, d], filter: .init())
        // Names folded the same are one place, counted once per entry, shown as first seen.
        #expect(
            r.places == [
                PlaceMatch(name: "Parque Ibirapuera", entryCount: 2),
                PlaceMatch(name: "Parque Água Branca", entryCount: 1),
                PlaceMatch(name: "Parque Augusta", entryCount: 1),
            ])
        // Counted over the entries that pass the filter.
        let filtered = EntrySearch.search("ibirapuera", in: [a, b, c, d], filter: .init(withPhotos: true))
        #expect(filtered.places.isEmpty && filtered.isEmpty)
        // A place needs every word in its name.
        let two = EntrySearch.search("parque augusta", in: [a, b, c, d], filter: .init())
        #expect(two.places.map(\.name) == ["Parque Augusta"])
    }

    @Test func hitCarriesWhatTheRowShows() {
        let photo = MediaRef(link: .immich(assetId: "first"), type: .video)
        var e = entry("2026-12-17", title: "Late swim", body: "Cold water.", places: [place("Ubatuba"), place("Praia")])
        e.media = [photo, MediaRef(link: .immich(assetId: "second"), type: .photo)]
        let hit = hits(EntrySearch.search("cold", in: [e], filter: .init()))[0]
        #expect(hit.id == e.id && hit.day == "2026-12-17")
        #expect(hit.placeNames == ["Ubatuba", "Praia"])
        #expect(hit.firstMedia == photo)
        #expect(hit.title?.text == "Late swim")
    }

    /// One index serves many searches and gives the same results as a search on the entries.
    @Test func indexMatchesDirectSearch() {
        let entries = [
            entry("2026-12-02", title: "Praia", body: "sol e mar", media: 1),
            entry("2025-01-01", body: "praia de inverno", places: [place("Ubatuba")]),
        ]
        let index = SearchIndex(entries)
        #expect(index.count == 2 && index.years == [2026, 2025])
        for query in ["praia", "sol", "ubatuba", "x", ""] {
            for filter in [SearchFilter(), SearchFilter(withPhotos: true), SearchFilter(year: 2025)] {
                #expect(
                    EntrySearch.search(query, in: index, filter: filter)
                        == EntrySearch.search(query, in: entries, filter: filter))
            }
        }
    }

    /// An index built from an older one reads changed and new entries again and keeps the rest.
    @Test func indexReusesOnlyUnchangedEntries() {
        let kept = entry("2026-12-01", title: "Praia", body: "sol")
        var changed = entry("2026-12-02", body: "praia")
        let old = SearchIndex([changed, kept])
        changed.body = "neve na serra"
        let added = entry("2026-12-03", body: "neve de novo")
        let index = SearchIndex([added, changed, kept], reusing: old)
        #expect(hits(EntrySearch.search("neve", in: index, filter: .init())).map(\.id) == [added.id, changed.id])
        #expect(hits(EntrySearch.search("praia", in: index, filter: .init())).map(\.id) == [kept.id])
        // A deleted entry is gone.
        let fewer = SearchIndex([kept], reusing: index)
        #expect(EntrySearch.search("neve", in: fewer, filter: .init()).isEmpty)
        #expect(fewer.years == [2026] && fewer.count == 1)
    }

    /// Prints how long the index and a few searches take for a journal shaped like the import (850 entries, Markdown
    /// with single newlines, Portuguese text). Asserts only that the work was done.
    @Test func journalOf850Timings() {
        let words = [
            "fomos", "à", "praia", "coração", "cheio", "não", "sei", "muito", "sol", "café", "manhã", "então",
            "amigos", "jantar", "São", "Paulo", "caminhada", "parque", "chuva", "livro", "**grato**", "pela",
            "família", "_hoje_",
        ]
        var entries: [Entry] = []
        for n in 0..<850 {
            var body = ""
            var k = n
            while body.count < 1_500 {
                k = (k &* 1_103_515_245 &+ 12_345) & 0x7fff_ffff
                body += words[k % words.count] + (k % 11 == 0 ? "\n" : " ")
            }
            body += "\nCoração."
            let day = String(format: "2024-%02d-%02d", n % 12 + 1, n % 28 + 1)
            entries.append(entry(day, title: "Dia \(n)", body: body, places: n % 5 == 0 ? [place("Ibirapuera")] : []))
        }
        let clock = ContinuousClock()
        var index: SearchIndex?
        let build = clock.measure { index = SearchIndex(entries) }
        guard let index else { return }
        var broad = SearchResults.empty
        let broadTime = clock.measure { broad = EntrySearch.search("coracao", in: index, filter: .init()) }
        var miss = SearchResults.empty
        let missTime = clock.measure { miss = EntrySearch.search("praia xyzzy", in: index, filter: .init()) }
        #expect(broad.months.flatMap(\.hits).count == 850)
        #expect(miss.isEmpty)
        print("OpenJournal search, 850 entries: index \(build), broad query \(broadTime), miss \(missTime)")
    }
}
