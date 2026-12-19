import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// What the "Your day" card puts into the draft: extras (a tap adds, a second tap removes), places from photos, and
/// prompts and bullets at the end of the text. The card itself never changes the draft.
@MainActor
struct EditorDraftExtrasTests {
    static let evening = Date(timeIntervalSince1970: 1_797_714_000)

    static let sleepExtra = Extra(kind: "sleep", text: "6 h 5 min asleep, less than usual · 23:55–06:20")

    static let sleepItem = DayItem(
        id: "sleep", kind: .sleep, title: "6 h 5 min", detail: "23:55–06:20 · less than usual", extra: sleepExtra,
        bullet: nil, accessibilityText: "Sleep: 6 h 5 min asleep, less than usual, 23:55 to 06:20")

    static let imported = Extra(kind: "workout", text: "Imported")

    static let ibirapuera = PhotoPlace(
        place: Place(
            name: "Ibirapuera Park", address: "São Paulo", latitude: -23.5874, longitude: -46.6576, source: .photo),
        first: evening, last: evening, count: 4)

    static func entry(body: String, extras: [Extra] = [], places: [Place] = []) -> Entry {
        Entry(
            id: UUID(), day: "2026-12-18", timeZone: "UTC", createdAt: evening, updatedAt: evening, title: "Walk",
            body: body, places: places, extras: extras, source: extras.isEmpty ? nil : "apple-journal:ABC")
    }

    /// Opening an entry with the card and loading the card is never a change: no save, and Cancel closes.
    @Test func cardNeverChangesTheDraft() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let entry = try await repository.save(Self.entry(body: "Walk", extras: [Self.imported]), original: nil)
        let draft = EditorDraft(repository: repository, entry: entry)
        #expect(draft.extras == [Self.imported])

        let suite = "EditorDraftExtrasTests-\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        var config = AppConfig(defaults: try #require(UserDefaults(suiteName: suite)))
        config.yourDay = .on
        let card = YourDayModel(
            day: entry.day, today: entry.day, config: config, health: DemoHealth(), calendar: DemoCalendar(),
            places: DemoDayPlaces())
        await card.load()
        #expect(!card.items.isEmpty)
        #expect(!card.places.isEmpty)

        #expect(!draft.hasUnsavedChanges)
        #expect(!draft.hasChangesToKeep)
        try await draft.save()
        #expect(repository.entries == [entry])
        #expect(draft.cancel() == .close)
    }

    /// A tap adds the item after the entry's extras; a second tap takes it out again, and the draft is as it was.
    @Test func toggleTwiceIsNoChange() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let entry = try await repository.save(Self.entry(body: "Walk", extras: [Self.imported]), original: nil)
        let draft = EditorDraft(repository: repository, entry: entry)
        #expect(!draft.isAdded(Self.sleepItem))

        draft.toggle(Self.sleepItem)
        #expect(draft.isAdded(Self.sleepItem))
        #expect(draft.hasUnsavedChanges)
        #expect(draft.extras.last == Self.sleepExtra)
        #expect(draft.extras.first == Self.imported)
        #expect(draft.cancel() == .askToDiscard)

        draft.toggle(Self.sleepItem)
        #expect(!draft.isAdded(Self.sleepItem))
        #expect(!draft.hasUnsavedChanges)
        #expect(draft.extras == [Self.imported])
        #expect(draft.cancel() == .close)
    }

    /// Added items are saved inside the sealed entry. An entry with only added items is something to keep.
    @Test func extrasAreSaved() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let draft = EditorDraft(repository: repository, entry: nil)
        #expect(!draft.canFinish)

        draft.toggle(Self.sleepItem)
        #expect(draft.text == "- ")
        #expect(draft.canFinish)
        #expect(draft.hasChangesToKeep)
        #expect(await draft.finish() == .saved)
        #expect(repository.entries.first?.extras == [Self.sleepExtra])

        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries.first?.extras == [Self.sleepExtra])
        // The Health numbers live only inside the sealed entry.
        let bytes = EditorDraftEditingTests.storedBytes(journal)
        for secret in ["23:55–06:20", "6 h 5 min asleep"] {
            #expect(bytes.range(of: Data(secret.utf8)) == nil)
        }
    }

    /// A place from the day's photos is added as a photo place; a second tap removes it. A place with the same name
    /// already in the entry counts as the same place.
    @Test func placeToggle() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let draft = EditorDraft(repository: repository, entry: nil)
        #expect(!draft.hasPlace(Self.ibirapuera))

        draft.togglePlace(Self.ibirapuera)
        #expect(draft.places == [Self.ibirapuera.place])
        #expect(draft.places.first?.source == .photo)
        #expect(draft.hasPlace(Self.ibirapuera))
        #expect(draft.canFinish)
        draft.togglePlace(Self.ibirapuera)
        #expect(draft.places.isEmpty)
        #expect(!draft.hasPlace(Self.ibirapuera))
        #expect(!draft.hasUnsavedChanges)

        let park = Place(name: "ibirapuera park ", latitude: -23.58, longitude: -46.65, source: .search)
        let market = Place(name: "Pinheiros market", latitude: -23.56, longitude: -46.69, source: .search)
        let entry = try await repository.save(Self.entry(body: "Walk", places: [park, market]), original: nil)
        let edit = EditorDraft(repository: repository, entry: entry)
        #expect(edit.hasPlace(Self.ibirapuera))
        edit.togglePlace(Self.ibirapuera)
        #expect(edit.places == [market])
        #expect(!edit.hasPlace(Self.ibirapuera))
        edit.togglePlace(Self.ibirapuera)
        #expect(edit.places == [market, Self.ibirapuera.place])
    }

    /// A prompt and a bullet go at the end of the text by the Markdown rules, and each is a change.
    @Test func insertsChangeText() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let draft = EditorDraft(repository: repository, entry: nil)
        #expect(!draft.hasUnsavedChanges)

        draft.insertPrompt("How was today's run?")
        #expect(draft.text == "How was today's run?\n")
        #expect(draft.hasUnsavedChanges)
        draft.insertBullet("Dentist")
        #expect(draft.text == "How was today's run?\n- Dentist\n- ")

        let entry = try await repository.save(Self.entry(body: "Gym"), original: nil)
        let edit = EditorDraft(repository: repository, entry: entry)
        #expect(!edit.hasUnsavedChanges)
        edit.insertBullet("Running 5.2 km")
        #expect(edit.text == "Gym\n- Running 5.2 km\n- ")
        #expect(edit.hasUnsavedChanges)
        #expect(edit.cancel() == .askToDiscard)
    }
}
