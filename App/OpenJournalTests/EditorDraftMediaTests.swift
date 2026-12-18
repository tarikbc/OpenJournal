import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// The editor draft keeps the photos and places of Today's photos and saves them inside the sealed entry.
@MainActor
struct EditorDraftMediaTests {
    static let pending = PendingPhoto(
        localIdentifier: "LOCAL-1", sha1Base64: "qZk+NkcGgWq6PiVxeFDCbJzQ2J0=",
        capturedAt: Date(timeIntervalSince1970: 1_797_418_462), pixelWidth: 4032, pixelHeight: 3024)
    static let immichId = "6f1c2a50-0001-4a8e-9c1d-000000000001"
    static let media = [
        MediaRef(link: .pending(pending), type: .photo),
        MediaRef(link: .immich(assetId: immichId), type: .video),
    ]
    static let place = Place(
        name: "Pinheirosmarketplace", address: "Town", latitude: -23.5617, longitude: -46.6917, source: .photo)

    @Test func picksAreSavedInsideTheSealedEntry() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()

        // Add from "+": the sheet's day, its photos and place; no text is needed.
        let draft = EditorDraft(
            repository: repository, entry: nil, day: "2026-12-16", media: Self.media, places: [Self.place])
        #expect(EntryDay.string(from: draft.day) == "2026-12-16")
        #expect(draft.hasUnsavedChanges)
        #expect(draft.canFinish)
        #expect(await draft.finish() == .saved)
        let saved = try #require(repository.entries.first)
        #expect(saved.day == "2026-12-16")
        #expect(saved.media == Self.media)
        #expect(saved.places == [Self.place])
        #expect(!draft.hasUnsavedChanges)

        // The next unlock reads them back from the sealed entry.
        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries.first?.media == Self.media)
        #expect(reopened.entries.first?.places == [Self.place])

        // Nothing on disk holds them in plain form: not the place name, the coordinates, nor the local identifier.
        let files = FileManager.default.enumerator(at: journal.folder.url, includingPropertiesForKeys: nil)
        var bytes = Data()
        while let url = files?.nextObject() as? URL {
            if let data = try? Data(contentsOf: url) { bytes.append(data) }
        }
        #expect(!bytes.isEmpty)
        for secret in ["Pinheirosmarketplace", "-23.5617", "LOCAL-1", Self.immichId] {
            #expect(bytes.range(of: Data(secret.utf8)) == nil)
        }
    }

    @Test func addingKeepsOrderAndSkipsDuplicates() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()

        // Skip: an empty new entry on the sheet's day, nothing to save yet.
        let skipped = EditorDraft(repository: repository, entry: nil, day: "2026-12-16")
        #expect(!skipped.hasUnsavedChanges)
        #expect(!skipped.canFinish)
        #expect(EntryDay.string(from: skipped.day) == "2026-12-16")
        // Not a day: the journal day.
        let now = Date()
        let fallback = EditorDraft(repository: repository, entry: nil, now: now, day: "2026-02-31")
        #expect(EntryDay.string(from: fallback.day) == EntryDay.journalDay(for: now))

        // An open entry: its own media; Today's photos adds after them, once each.
        var entry = Entry(
            id: UUID(), day: "2026-12-10", timeZone: "UTC", createdAt: Date(), updatedAt: Date(), body: "text",
            media: [Self.media[1]], places: [Self.place])
        entry = try await repository.save(entry, original: nil)
        let draft = EditorDraft(repository: repository, entry: entry, day: "2026-12-16", media: Self.media)
        #expect(EntryDay.string(from: draft.day) == "2026-12-10")
        #expect(draft.media == [Self.media[1]])
        #expect(!draft.hasUnsavedChanges)

        var renamed = Self.place
        renamed.name = " PINHEIROSMARKETPLACE "
        let other = Place(name: "Square", latitude: 1, longitude: 2, source: .photo)
        draft.add(media: Self.media, places: [renamed, other])
        #expect(draft.media == [Self.media[1], Self.media[0]])
        #expect(draft.places == [Self.place, other])
        #expect(draft.hasUnsavedChanges)
        try await draft.save()
        #expect(repository.entries.first { $0.id == entry.id }?.media == [Self.media[1], Self.media[0]])

        // Removing a photo is a change too.
        draft.media.removeFirst()
        #expect(draft.hasUnsavedChanges)
    }
}
