import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The mood sheet in the draft: Save replaces the entry's first mood (other moods stay), "Remove mood" removes it, and
/// only a check-in saved in this editor is marked to go to Apple Health (`moodToWrite`), never the entry's own mood or
/// the Health mood from the "Your day" card.
@MainActor
struct EditorDraftMoodTests {
    static let evening = Date(timeIntervalSince1970: 1_797_714_000)

    static let sleep = Extra(kind: "sleep", text: "6 h 5 min asleep, less than usual · 23:55–06:20")

    static let happy = MoodCheckIn(valence: .pleasant, labels: [.happy], associations: [.friends])

    static func entry(extras: [Extra]) -> Entry {
        Entry(
            id: UUID(), day: "2026-12-18", timeZone: "UTC", createdAt: evening, updatedAt: evening, title: "Walk",
            body: "Walk", extras: extras, source: "apple-journal:ABC")
    }

    @Test func setMoodReplacesFirstMood() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let sad = Extra(kind: "mood", text: "Sad")
        let calm = Extra(kind: "mood", text: "Calm")
        let entry = try await repository.save(Self.entry(extras: [Self.sleep, sad, calm]), original: nil)
        let draft = EditorDraft(repository: repository, entry: entry)
        #expect(draft.mood == MoodCheckIn.parse("Sad"))
        #expect(draft.moodToWrite == nil)

        draft.setMood(MoodCheckIn(valence: .pleasant, labels: [.happy]))
        #expect(draft.extras == [Self.sleep, Extra(kind: "mood", text: "Happy"), calm])
        #expect(draft.mood == MoodCheckIn(valence: .pleasant, labels: [.happy]))
        #expect(draft.moodToWrite == MoodCheckIn(valence: .pleasant, labels: [.happy]))
        #expect(draft.hasUnsavedChanges)

        // A new entry without a mood gets one at the end.
        let fresh = EditorDraft(repository: repository, entry: nil, now: Self.evening)
        #expect(fresh.mood == nil)
        fresh.setMood(Self.happy)
        #expect(fresh.extras == [Extra(kind: "mood", text: "Happy · Friends")])
        #expect(fresh.canFinish)
    }

    /// An imported mood opens in the sheet with its words picked; with no change Save stays off, so `setMood` is not
    /// called and the draft has nothing to save.
    @Test func openingMoodSheetChangesNothing() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let text = "Calm, Content · Family"
        let entry = try await repository.save(
            Self.entry(extras: [Extra(kind: "mood", text: text)]), original: nil)
        let draft = EditorDraft(repository: repository, entry: entry)

        let sheet = MoodSheetModel(current: draft.mood)
        #expect(sheet.labels == [.calm, .content])
        #expect(sheet.associations == [.family])
        #expect(MoodSheetModel(current: MoodCheckIn.parse(text)).hasChanges == false)
        #expect(!sheet.hasChanges)
        #expect(!draft.hasUnsavedChanges)
        #expect(draft.moodToWrite == nil)
        #expect(draft.cancel() == .close)
    }

    /// The sheet opened again in the same editor starts on the valence picked there, not on the one its text reads as
    /// ("Calm" alone reads as Pleasant), and a second Save keeps it for Apple Health.
    @Test func reopeningKeepsTheValence() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let draft = EditorDraft(repository: repository, entry: nil, now: Self.evening)

        let first = MoodSheetModel(current: draft.mood)
        first.valence = .veryPleasant
        first.toggle(.calm)
        draft.setMood(first.result)
        #expect(draft.extras == [Extra(kind: "mood", text: "Calm")])

        let again = MoodSheetModel(current: draft.mood)
        #expect(again.valence == .veryPleasant)
        #expect(again.labels == [.calm])
        #expect(!again.hasChanges)
        again.toggle(MoodAssociation.work)
        draft.setMood(again.result)
        #expect(draft.extras == [Extra(kind: "mood", text: "Calm · Work")])
        #expect(draft.moodToWrite?.valence == .veryPleasant)
        #expect(draft.moodToWrite == MoodCheckIn(valence: .veryPleasant, labels: [.calm], associations: [.work]))

        // Once the card's Health mood takes the check-in out, the entry's mood is read from its text again.
        draft.removeMood()
        draft.setMood(MoodCheckIn(valence: .veryPleasant, labels: [.calm]))
        let item = DayItem(
            id: "mood", kind: .mood, title: "Calm", detail: "Mood from Health",
            extra: Extra(kind: "mood", text: "Calm"), bullet: nil, accessibilityText: "Mood: Calm")
        draft.toggle(item)
        draft.toggle(item)
        #expect(draft.moodToWrite == nil)
        #expect(draft.mood?.valence == .pleasant)
    }

    @Test func removeMoodClearsWrite() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let entry = try await repository.save(Self.entry(extras: [Self.sleep]), original: nil)
        let draft = EditorDraft(repository: repository, entry: entry)

        draft.setMood(Self.happy)
        #expect(draft.moodToWrite == Self.happy)
        draft.removeMood()
        #expect(!draft.extras.contains { $0.kind == "mood" })
        #expect(draft.extras == [Self.sleep])
        #expect(draft.mood == nil)
        #expect(draft.moodToWrite == nil)
        #expect(!draft.hasUnsavedChanges)

        // "Remove mood" on an imported mood removes the first one only.
        let two = try await repository.save(
            Self.entry(extras: [Extra(kind: "mood", text: "Sad"), Extra(kind: "mood", text: "Calm")]), original: nil)
        let other = EditorDraft(repository: repository, entry: two)
        other.removeMood()
        #expect(other.extras == [Extra(kind: "mood", text: "Calm")])
        #expect(other.moodToWrite == nil)
    }

    /// The card's Health mood is not the user's check-in: a tap on it that removes the sheet's mood also drops the
    /// write, and adding Health's mood never sets one.
    @Test func cardMoodTapDropsTheWrite() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let draft = EditorDraft(repository: repository, entry: nil, now: Self.evening)
        let healthMood = MoodCheckIn(valence: .pleasant, labels: [.calm], associations: [.work])
        let item = DayItem(
            id: "mood", kind: .mood, title: "Calm", detail: "Mood from Health", extra: healthMood.extra, bullet: nil,
            accessibilityText: "Mood: Calm · Work")

        draft.setMood(Self.happy)
        #expect(draft.isAdded(item))
        draft.toggle(item)
        #expect(draft.mood == nil)
        #expect(draft.moodToWrite == nil)
        draft.toggle(item)
        #expect(draft.mood == healthMood)
        #expect(draft.moodToWrite == nil)
    }
}
