import Foundation
import Testing

@testable import OpenJournalCore

@Suite struct MoodSuggestionTests {
    private func entry(
        day: String = "2026-03-01", title: String? = nil, body: String, media: [MediaRef] = [],
        extras: [Extra] = [], conflictOf: UUID? = nil
    ) -> Entry {
        Entry(
            id: UUID(), day: day, timeZone: "UTC", createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0), title: title, body: body, media: media, extras: extras,
            conflictOf: conflictOf)
    }

    private let longText = "Today I walked along the river with my sister and we talked for hours about everything."

    @Test func textJoinsTitleAndPlainBody() {
        let e = entry(title: "A good walk", body: "- **Walked** by the river\n- talked with my sister about many things")
        let text = MoodSuggestionText.text(of: e, hasDefaultTitle: { _ in false })
        #expect(text == "A good walk\n\nWalked by the river\ntalked with my sister about many things")

        let noTitle = MoodSuggestionText.text(of: e, hasDefaultTitle: { _ in true })
        #expect(noTitle?.hasPrefix("A good walk") == false)
        #expect(noTitle?.contains("Walked by the river") == true)
    }

    @Test func textIsCutAtAWord() throws {
        let body = String(repeating: "abcdef ", count: 1000)
        #expect(body.count > 7000 - 1)
        let text = try #require(MoodSuggestionText.text(of: entry(body: body), hasDefaultTitle: { _ in false }))
        #expect(text.count <= MoodSuggestionText.maxCharacters)
        #expect(text.hasSuffix("abcdef"))
        #expect(!text.hasSuffix(" "))
    }

    /// A text is cut to a limit at a word boundary; a text within the limit stays as it is.
    @Test func cutAtAWord() {
        let text = String(repeating: "abcdef ", count: 400).trimmingCharacters(in: .whitespaces)
        let cut = MoodSuggestionText.cut(text, to: 2000)
        #expect(cut.count <= 2000)
        #expect(cut.count > 1990)
        #expect(cut.hasSuffix("abcdef"))
        #expect(text.hasPrefix(cut))

        // The limit ends right before a space: the words up to it stay.
        let exact = MoodSuggestionText.cut("abc def ghi", to: 7)
        #expect(exact == "abc def")
        // No space before the limit: a hard cut.
        #expect(MoodSuggestionText.cut("abcdefghij", to: 4) == "abcd")
        #expect(MoodSuggestionText.cut("short text", to: 2000) == "short text")
    }

    /// The live suggestion's context: the day's stress level on a line of its own after the entry's text; without a
    /// level the text stays as it is.
    @Test func stressContextLine() {
        #expect(
            MoodSuggestionText.withStressContext(longText, level: .elevated)
                == longText + "\n\nContext: stress level Elevated.")
        #expect(
            MoodSuggestionText.withStressContext(longText, level: .low) == longText + "\n\nContext: stress level Low.")
        #expect(MoodSuggestionText.withStressContext(longText, level: nil) == longText)
        for level in StressLevel.allCases {
            #expect(MoodSuggestionText.stressContext(level) == "Context: stress level \(level.title).")
        }
    }

    @Test func candidatesSkipEntriesWithoutText() {
        let photo = MediaRef(link: .immich(assetId: "a"), type: .photo)
        let old = entry(day: "2026-01-01", body: longText)
        let new = entry(day: "2026-03-05", body: longText)
        let new2 = entry(day: "2026-03-05", body: longText + " Again.")
        let photoOnly = entry(day: "2026-03-02", body: "", media: [photo])
        let emptyBullets = entry(day: "2026-03-02", body: "- \n- \n")
        let dateOnly = entry(day: "2026-03-02", title: "Sunday, March 1", body: "")
        let hasMood = entry(day: "2026-03-02", body: longText, extras: [Extra(kind: "mood", text: "Happy")])
        let conflict = entry(day: "2026-03-02", body: longText, conflictOf: UUID())
        let all = [old, photoOnly, new, emptyBullets, dateOnly, hasMood, conflict, new2]
        let result = MoodBackfill.candidates(all, hasDefaultTitle: { $0.title == "Sunday, March 1" })
        #expect(result.map(\.id) == [new.id, new2.id, old.id])
    }

    @Test func applyingAddsTheMoodOnce() throws {
        let check = MoodCheckIn(valence: .pleasant, labels: [.happy, .grateful], associations: [.family])
        let s = MoodSuggestion(checkIn: check, confidence: .high)
        let e = entry(body: longText, extras: [Extra(kind: "other", text: "x")])
        let applied = try #require(MoodBackfill.applying(s, to: e))
        #expect(applied.extras.last == check.extra)
        #expect(applied.extras.last?.text == "Happy, Grateful · Family")
        var expected = e
        expected.extras.append(check.extra)
        #expect(applied == expected)
        #expect(MoodBackfill.applying(s, to: applied) == nil)
    }

    @Test func policy() {
        let c = MoodCheckIn(valence: .neutral)
        #expect(!MoodBackfill.needsReview(MoodSuggestion(checkIn: c, confidence: .high)))
        #expect(!MoodBackfill.needsReview(MoodSuggestion(checkIn: c, confidence: .medium)))
        #expect(MoodBackfill.needsReview(MoodSuggestion(checkIn: c, confidence: .low)))
    }
}
