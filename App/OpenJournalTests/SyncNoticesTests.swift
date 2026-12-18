import Foundation
import OpenJournalCore
import Testing
@testable import OpenJournal

/// Sync notices: the badges of an entry ("Conflict copy", "Not sent", "Not synced"), the lines of the timeline and of
/// Settings after a sync (conflict copies, entries that do not open, entries not sent), and the conflict banner's
/// actions ("Show the other version", "Remove the mark").
@MainActor
struct SyncNoticesTests {
    private static let written = Date(timeIntervalSince1970: 1_797_516_309)

    private func entry(_ body: String, title: String? = "Lunch") -> Entry {
        Entry(
            id: UUID(), day: "2026-12-16", timeZone: "America/Sao_Paulo", createdAt: Self.written,
            updatedAt: Self.written, title: title, body: body)
    }

    private static let conflictOne = "1 entry changed on two devices. Both versions are kept."
    private static let unreadableOne = "1 entry cannot be opened on this iPhone. It stays saved."
    private static let unreadableHelp = """
        They were saved by a newer OpenJournal or with another journal key. Update the app, or check your recovery key.
        """
    private static let unreadableHelpOne = """
        It was saved by a newer OpenJournal or with another journal key. Update the app, or check your recovery key.
        """

    /// The badges of `entry` as the timeline shows them now.
    private func badges(_ entry: Entry, in repository: JournalRepository, notSent: Set<UUID>) -> [EntryBadge] {
        SyncNotices.badges(for: entry, unsyncedIDs: repository.unsyncedIDs, notSent: notSent)
    }

    // MARK: Badges

    @Test func conflictCopyBadge() {
        let original = entry("Lunch with Ana.")
        var copy = entry("Lunch with Ana. Too much farofa.")
        copy.conflictOf = original.id
        #expect(SyncNotices.badges(for: copy, unsyncedIDs: [], notSent: []) == [.conflictCopy])
        #expect(SyncNotices.badges(for: copy, unsyncedIDs: [copy.id], notSent: []) == [.conflictCopy, .notSynced])
        #expect(SyncNotices.badges(for: original, unsyncedIDs: [], notSent: []).isEmpty)
        #expect(SyncNotices.badges(for: original, unsyncedIDs: [original.id], notSent: []) == [.notSynced])
        let all: [EntryBadge] = [.conflictCopy, .notSent, .notSynced]
        #expect(all.map(\.rawValue) == ["Conflict copy", "Not sent", "Not synced"])
    }

    @Test func rejectedShowsNotSent() async throws {
        let refused = entry("A long day, with many photos.")
        let api = RejectingJournalAPI(InMemoryJournalAPI(), refusing: [refused.id])
        let journal = try TestJournal(api: api)
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let stored = try await repository.save(refused, original: nil)
        let sent = try await repository.save(entry("Short."), original: nil)
        let error = await repository.sync()
        #expect(error == nil)

        let notices = SyncNotices(repository: repository)
        #expect(notices.notSent == [stored.id])
        #expect(repository.unsyncedIDs == [stored.id])
        // Refused: "Not sent", never also "Not synced". Sent: no badge.
        #expect(badges(stored, in: repository, notSent: notices.notSent) == [.notSent])
        #expect(badges(sent, in: repository, notSent: notices.notSent).isEmpty)
        // An edit not sent yet is "Not synced"; a refused conflict copy keeps both marks.
        var edited = sent
        edited.body = "Short, then longer."
        let waiting = try await repository.save(edited, original: sent)
        #expect(badges(waiting, in: repository, notSent: notices.notSent) == [.notSynced])
        var copy = stored
        copy.conflictOf = UUID()
        #expect(SyncNotices.badges(for: copy, unsyncedIDs: [copy.id], notSent: [copy.id]) == [.conflictCopy, .notSent])

        // Each sync tries again. Refused again: still "Not sent". Taken: no badge, nothing in Settings.
        _ = await repository.sync()
        #expect(SyncNotices(repository: repository).notSent == [stored.id])
        await api.refuse([])
        _ = await repository.sync()
        let after = SyncNotices(repository: repository)
        #expect(after.notSent.isEmpty && after.settingsLines.isEmpty)
        #expect(badges(stored, in: repository, notSent: after.notSent).isEmpty)
    }

    // MARK: Lines

    @Test func timelineNoticeAfterConflict() async throws {
        let api = InMemoryJournalAPI()
        let key = JournalKey.generate()
        let a = try TestJournal(api: api, key: key)
        let b = try TestJournal(api: api, key: key)
        defer {
            a.cleanUp()
            b.cleanUp()
        }
        try await a.repository.load()
        try await b.repository.load()
        let lunch = try await a.repository.save(entry("Lunch with Ana."), original: nil)
        _ = await a.repository.sync()
        _ = await b.repository.sync()
        let onB = try #require(b.repository.entries.first { $0.id == lunch.id })
        #expect(SyncNotices(repository: b.repository).timelineLines.isEmpty)

        // A and B edit the entry offline. A syncs first, then B: B keeps its edit as a copy.
        var fromA = lunch
        fromA.body = "Lunch with Ana and the cousins."
        _ = try await a.repository.save(fromA, original: lunch)
        var fromB = onB
        fromB.body = "Lunch with Ana. Too much farofa."
        _ = try await b.repository.save(fromB, original: onB)
        let errorA = await a.repository.sync()
        let errorB = await b.repository.sync()
        #expect(errorA == nil && errorB == nil)

        let notices = SyncNotices(repository: b.repository)
        #expect(notices.conflictCopies == 1)
        #expect(notices.timelineLines == [Self.conflictOne])
        #expect(SyncNotices(repository: a.repository).timelineLines.isEmpty)
        let copy = try #require(b.repository.entries.first { $0.conflictOf == lunch.id })
        #expect(copy.body == "Lunch with Ana. Too much farofa.")
        #expect(b.repository.entries.first { $0.id == lunch.id }?.body == "Lunch with Ana and the cousins.")
        #expect(badges(copy, in: b.repository, notSent: notices.notSent) == [.conflictCopy])

        // The line is about the last sync only: a later sync with no new conflict clears it. The copy keeps its badge.
        _ = await b.repository.sync()
        let later = SyncNotices(repository: b.repository)
        #expect(later.timelineLines.isEmpty && later.settingsLines.isEmpty)
        #expect(badges(copy, in: b.repository, notSent: later.notSent) == [.conflictCopy])
        // Plural; a count of 0 shows no line.
        #expect(
            SyncNotices(conflictCopies: 2, unreadable: 0, notSent: []).timelineLines
                == ["2 entries changed on two devices. Both versions are kept."])
        #expect(SyncNotices(conflictCopies: 0, unreadable: 0, notSent: []).timelineLines.isEmpty)
    }

    @Test func unreadableNotice() async throws {
        let api = InMemoryJournalAPI()
        let phone = try TestJournal(api: api)
        // Another journal key on the same server.
        let other = try TestJournal(api: api)
        defer {
            phone.cleanUp()
            other.cleanUp()
        }
        try await phone.repository.load()
        try await other.repository.load()
        _ = try await other.repository.save(entry("Sealed with another key."), original: nil)
        _ = await other.repository.sync()
        _ = await phone.repository.sync()

        let notices = SyncNotices(repository: phone.repository)
        #expect(phone.repository.entries.isEmpty && notices.unreadable == 1)
        #expect(notices.timelineLines == [Self.unreadableOne])
        #expect(notices.settingsLines == [Self.unreadableOne, Self.unreadableHelpOne])
        // The line stays while the entry does not open, after later syncs too.
        _ = await phone.repository.sync()
        #expect(SyncNotices(repository: phone.repository).timelineLines == [Self.unreadableOne])

        _ = try await other.repository.save(entry("Another one."), original: nil)
        _ = await other.repository.sync()
        _ = await phone.repository.sync()
        let two = SyncNotices(repository: phone.repository)
        let unreadableTwo = "2 entries cannot be opened on this iPhone. They stay saved."
        #expect(two.timelineLines == [unreadableTwo])
        #expect(two.settingsLines == [unreadableTwo, Self.unreadableHelp])
    }

    @Test func unreadableHelpCountsEntries() {
        // One entry: "It was saved"; two or more: "They were saved".
        #expect(
            SyncNotices(conflictCopies: 0, unreadable: 1, notSent: []).settingsLines
                == [Self.unreadableOne, Self.unreadableHelpOne])
        #expect(
            SyncNotices(conflictCopies: 0, unreadable: 2, notSent: []).settingsLines
                == ["2 entries cannot be opened on this iPhone. They stay saved.", Self.unreadableHelp])
    }

    @Test func notSentSettingsLine() async throws {
        let first = entry("One.")
        let second = entry("Two.")
        let api = RejectingJournalAPI(InMemoryJournalAPI(), refusing: [first.id, second.id])
        let journal = try TestJournal(api: api)
        defer { journal.cleanUp() }
        try await journal.repository.load()
        _ = try await journal.repository.save(first, original: nil)
        _ = try await journal.repository.save(second, original: nil)
        _ = await journal.repository.sync()

        let notices = SyncNotices(repository: journal.repository)
        #expect(notices.notSent == [first.id, second.id])
        #expect(notices.settingsLines == ["2 entries were not sent. OpenJournal tries again at each sync."])
        // Settings only: the timeline shows the badges, not this line.
        #expect(notices.timelineLines.isEmpty)
        #expect(
            SyncNotices(conflictCopies: 0, unreadable: 0, notSent: [first.id]).settingsLines
                == ["1 entry was not sent. OpenJournal tries again at each sync."])
        // Every line, in order; a count of 0 shows no line.
        #expect(
            SyncNotices(conflictCopies: 1, unreadable: 1, notSent: [first.id]).settingsLines == [
                Self.conflictOne, Self.unreadableOne, Self.unreadableHelpOne,
                "1 entry was not sent. OpenJournal tries again at each sync.",
            ])
        #expect(SyncNotices(conflictCopies: 0, unreadable: 0, notSent: []).settingsLines.isEmpty)
    }

    // MARK: The conflict banner

    @Test func removeMarkKeepsText() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let lunch = try await repository.save(entry("Lunch with Ana."), original: nil)
        var first = lunch
        first.body = "Lunch with Ana and the cousins."
        let current = try await repository.save(first, original: lunch)
        // Saved over a stale original: the edit is kept as a copy.
        var stale = lunch
        stale.body = "Lunch with Ana. Too much farofa."
        let copy = try await repository.save(stale, original: lunch)
        #expect(copy.conflictOf == lunch.id && repository.entries.count == 2)

        let unmarked = try await repository.removeConflictMark(copy)
        #expect(unmarked.id == copy.id && unmarked.conflictOf == nil)
        #expect(unmarked.title == copy.title && unmarked.body == copy.body)
        #expect(unmarked.day == copy.day && unmarked.createdAt == copy.createdAt && unmarked.media == copy.media)
        #expect(repository.entries.count == 2 && repository.entries.allSatisfy { $0.conflictOf == nil })
        #expect(repository.entries.first { $0.id == copy.id } == unmarked)
        // A local edit that syncs, stored: the next unlock reads it.
        #expect(repository.unsyncedIDs.contains(copy.id))
        let reopened = journal.reopened()
        try await reopened.load()
        #expect(reopened.entries.first { $0.id == copy.id }?.conflictOf == nil)

        // The copy changed since it was shown (another device's edit): the mark stays and no new copy is made.
        var again = lunch
        again.body = "Lunch, the third version."
        let second = try await repository.save(again, original: lunch)
        var changed = second
        changed.body = "Changed on the iPad."
        _ = try await repository.save(changed, original: second)
        #expect(second.conflictOf == lunch.id && repository.entries.count == 3)
        await #expect(throws: JournalRepositoryError.changedSinceShown) {
            try await repository.removeConflictMark(second)
        }
        #expect(repository.entries.count == 3)
        #expect(!repository.entries.contains { $0.conflictOf == second.id })
        let kept = try #require(repository.entries.first { $0.id == second.id })
        #expect(kept.conflictOf == lunch.id && kept.body == "Changed on the iPad.")
        #expect(repository.entries.first { $0.id == lunch.id } == current)
    }

    @Test func otherVersionLookup() async throws {
        let journal = try TestJournal()
        defer { journal.cleanUp() }
        let repository = journal.repository
        try await repository.load()
        let lunch = try await repository.save(entry("Lunch with Ana."), original: nil)
        var first = lunch
        first.body = "Lunch with Ana and the cousins."
        let current = try await repository.save(first, original: lunch)
        var stale = lunch
        stale.body = "Lunch with Ana. Too much farofa."
        let copy = try await repository.save(stale, original: lunch)

        #expect(ConflictBanner.otherVersion(of: copy, in: repository.entries) == current)
        // Not a copy: no other version.
        #expect(ConflictBanner.otherVersion(of: current, in: repository.entries) == nil)
        // The original was deleted: none (the button is hidden).
        try await repository.delete(current)
        #expect(ConflictBanner.otherVersion(of: copy, in: repository.entries) == nil)
    }
}
