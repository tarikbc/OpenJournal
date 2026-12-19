import Foundation
import OpenJournalCore
import Synchronization
import Testing
@testable import OpenJournal

/// "Suggest moods": one run over the past entries that have no mood. Sure answers are saved over the entry as listed
/// and go to the "Saved automatically" list (Keep, Change, Undo), the others go to the review list (Accept, Change,
/// Skip); the reading sheet answers through the same calls. An entry changed since the list, deleted or open in the
/// editor is skipped, never overwritten; a model error skips one entry; Stop and the lock stop the run at once; the
/// screen stays awake only while a run is active; nothing goes to disk, UserDefaults or Apple Health. Every test uses
/// a fake model, never Apple Intelligence.
@MainActor
struct MoodSuggestionRunTests {
    // MARK: Fakes

    /// A model error for one entry. Its description holds the entry's text, as a real one can.
    private struct ModelError: Error, CustomStringConvertible {
        let description: String
    }

    /// Answers by keyword, as the app's fake: "gym" Happy · Fitness (high), "tired" Drained · Work (low), "pizza" Calm
    /// (medium), anything else Calm (low); "error" throws. It records every text it reads, and can hold the call for a keyword until it is
    /// released. A held call answers after the release also when the run stopped meanwhile (as a model that does not
    /// stop at once).
    private final class TestInferrer: MoodInferring {
        private struct Hold {
            let keyword: String
            let arrived: TestGate
            let release: TestGate
        }

        private struct State {
            var availability: MoodInferenceAvailability
            var texts: [String] = []
            var holds: [Hold] = []
        }

        private let state: Mutex<State>

        init(availability: MoodInferenceAvailability = .available) {
            state = Mutex(State(availability: availability))
        }

        /// Every text the model read, in order.
        var texts: [String] { state.withLock { $0.texts } }

        func set(_ availability: MoodInferenceAvailability) {
            state.withLock { $0.availability = availability }
        }

        /// The next call for a text with `keyword` opens `arrived`, then waits for `release`.
        func hold(_ keyword: String) -> (arrived: TestGate, release: TestGate) {
            let hold = Hold(keyword: keyword, arrived: TestGate(), release: TestGate())
            state.withLock { $0.holds.append(hold) }
            return (hold.arrived, hold.release)
        }

        func availability() -> MoodInferenceAvailability {
            state.withLock { $0.availability }
        }

        func suggest(for text: String) async throws -> MoodSuggestion {
            let hold = state.withLock { state -> Hold? in
                state.texts.append(text)
                guard let index = state.holds.firstIndex(where: { text.contains($0.keyword) }) else { return nil }
                return state.holds.remove(at: index)
            }
            if let hold {
                hold.arrived.open()
                await hold.release.wait()
            }
            if text.contains("error") { throw ModelError(description: text) }
            if text.contains("gym") { return MoodSuggestion(checkIn: MoodSuggestionRunTests.happy, confidence: .high) }
            if text.contains("tired") {
                return MoodSuggestion(checkIn: MoodSuggestionRunTests.drained, confidence: .low)
            }
            if text.contains("pizza") {
                return MoodSuggestion(checkIn: MoodSuggestionRunTests.calm, confidence: .medium)
            }
            return MoodSuggestion(checkIn: MoodSuggestionRunTests.calm, confidence: .low)
        }
    }

    /// Every `keepAwake` call, in order.
    private final class Awake {
        var calls: [Bool] = []
        var isOn: Bool { calls.last ?? false }
    }

    /// The entries open in the editor. `checked` sees each check (the run checks again right before a save).
    private final class OpenEntries {
        var ids: Set<UUID> = []
        var checked: (UUID) -> Void = { _ in }
    }

    /// The run's `saved` calls: each starts a sync in the app.
    private final class Syncs {
        var count = 0
    }

    /// Background time that iOS never ends early.
    @MainActor private final class HeldTime: BackgroundTime {
        func begin(_ name: String, expired: @escaping @MainActor () -> Void) -> BackgroundTimeToken {
            BackgroundTimeToken(rawValue: 1)
        }

        func end(_ token: BackgroundTimeToken) {}
    }

    /// Writes to Apple Health that never should happen.
    private final class FakeMoodWriter: MoodHealthWriting {
        private let saved = Mutex<[MoodCheckIn]>([])
        var saves: [MoodCheckIn] { saved.withLock { $0 } }
        func writeStatus() -> MoodWriteStatus { .allowed }
        func requestWrite() async -> MoodWriteStatus { .allowed }
        func save(_ checkIn: MoodCheckIn, at date: Date) async throws { saved.withLock { $0.append(checkIn) } }
    }

    // MARK: Entries

    nonisolated static let happy = MoodCheckIn(valence: .pleasant, labels: [.happy], associations: [.fitness])
    nonisolated static let drained = MoodCheckIn(
        valence: .slightlyUnpleasant, labels: [.drained], associations: [.work])
    nonisolated static let calm = MoodCheckIn(valence: .neutral, labels: [.calm])

    private func entry(_ day: String, title: String?, body: String, extras: [Extra] = []) -> Entry {
        let written = Date(timeIntervalSince1970: 1_797_516_309)
        return Entry(
            id: UUID(), day: day, timeZone: "America/Sao_Paulo", createdAt: written, updatedAt: written, title: title,
            body: body, extras: extras)
    }

    /// "gym": saved at once.
    private var gym: Entry {
        entry("2026-12-18", title: "Morning", body: "Went to the gym before work and felt strong all day long.")
    }

    /// "tired": to check.
    private var tired: Entry {
        entry("2026-12-17", title: "Long week", body: "So tired after the meetings that ran late again at the office.")
    }

    /// Neither: to check. Its title is the day's default title, so the model never reads it.
    private var calm: Entry {
        entry(
            "2026-12-16", title: EntryDay.defaultTitle(for: "2026-12-16"),
            body: "A slow walk by the river with nothing much to think about at all.")
    }

    /// "pizza": a medium answer, saved at once like a high one.
    private var pizza: Entry {
        entry("2026-12-10", title: "Friday", body: "A pizza on the sofa with a film and nobody else around at home.")
    }

    /// Has a mood already: never read.
    private var withMood: Entry {
        entry(
            "2026-12-15", title: "Dinner", body: "Long table, too much bread, the best kind of noise all night.",
            extras: [Extra(kind: "mood", text: "Joyful · Family")])
    }

    /// Too little text: never read.
    private var short: Entry {
        entry("2026-12-14", title: nil, body: "Gym.")
    }

    /// "gym" with photos, a place and Apple Journal extras: saved at once. Undo and Change must keep all of them.
    private var richGym: Entry {
        var rich = entry(
            "2026-12-13", title: "Pool and gym", body: "The pool, then the gym, and a long nap in the sun after it.",
            extras: [Extra(kind: "music", text: "Clair de Lune · Debussy"), Extra(kind: "weather", text: "Sunny · 28 °C")])
        rich.media = [MediaRef(link: .immich(assetId: "6f1c2a50-0001-4a8e-9c1d-000000000001"), type: .photo)]
        rich.places = [Place(name: "Clube", address: "São Paulo", latitude: -23.56, longitude: -46.65, source: .search)]
        rich.source = "apple-journal:pool-and-gym"
        return rich
    }

    /// Another "gym": saved at once.
    private var eveningGym: Entry {
        entry("2026-12-12", title: "Evening", body: "Back to the gym after work, short and good, then dinner at home.")
    }

    /// Neither: to check.
    private var dinnerOut: Entry {
        entry("2026-12-10", title: "Dinner out", body: "Dinner out with old friends, loud and warm, and far too much bread.")
    }

    /// The model fails on it.
    private var failing: Entry {
        entry("2026-12-19", title: "Odd day", body: "This one makes the model fail with an error about the words inside.")
    }

    /// A loaded repository on this iPhone holding `entries`, and the entries as saved.
    private func journal(_ entries: [Entry]) async throws -> (TestJournal, [Entry]) {
        let journal = try TestJournal()
        try await journal.repository.load()
        var saved: [Entry] = []
        for entry in entries { saved.append(try await journal.repository.save(entry, original: nil)) }
        return (journal, saved)
    }

    private func make(
        _ journal: TestJournal, inferrer: TestInferrer, open: OpenEntries = OpenEntries(), awake: Awake = Awake(),
        syncs: Syncs = Syncs()
    ) -> MoodSuggestionRun {
        MoodSuggestionRun(
            repository: journal.repository, inferrer: inferrer,
            isOpenInEditor: { id in
                open.checked(id)
                return open.ids.contains(id)
            },
            hasDefaultTitle: { EntryDay.isDefaultTitle($0.title, of: $0.day) }, keepAwake: { awake.calls.append($0) },
            saved: { syncs.count += 1 }, noteTime: .milliseconds(50))
    }

    private func stored(_ id: UUID, in journal: TestJournal) -> Entry? {
        journal.repository.entries.first { $0.id == id }
    }

    /// Waits until `condition` holds.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return condition()
    }

    // MARK: The run

    /// Plan calls 2 and 3: the run reads the entries with no mood and enough text, newest day first; a high or medium
    /// answer is saved as the mood extra over the entry as listed (nothing else changes); only low goes to the review list.
    @Test func confidentSavedOthersToReview() async throws {
        let (journal, saved) = try await journal([gym, tired, calm, withMood, short, pizza])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let awake = Awake()
        let run = make(journal, inferrer: inferrer, awake: awake)
        #expect(run.state == .idle)
        run.pageAppeared()

        run.start()
        #expect(run.state == .running(done: 0, total: 4))
        #expect(awake.isOn)
        await run.runTask?.value
        #expect(run.state == .finished(saved: 2, review: 2, skipped: 0))
        #expect(!awake.isOn)
        #expect(run.queue.isEmpty)

        // Entries with a mood or too little text never go to the model; a default title is not read.
        #expect(inferrer.texts.count == 4)
        #expect(inferrer.texts.first?.hasPrefix("Morning\n\nWent to the gym") == true)
        #expect(inferrer.texts.last?.hasPrefix("Friday\n\nA pizza on the sofa") == true)

        // The sure one: exactly the mood extra, nothing else changed.
        let gymStored = try #require(stored(saved[0].id, in: journal))
        var expected = try #require(
            MoodBackfill.applying(MoodSuggestion(checkIn: Self.happy, confidence: .high), to: saved[0]))
        expected.updatedAt = gymStored.updatedAt
        #expect(gymStored == expected)
        #expect(gymStored.extras == [Extra(kind: "mood", text: "Happy · Fitness")])

        // The others: listed as they were, newest day first, not saved.
        #expect(run.review.map(\.id) == [saved[1].id, saved[2].id])
        #expect(run.review.map(\.shown) == [saved[1], saved[2]])
        #expect(run.review.map(\.suggestion.confidence) == [.low, .low])
        #expect(run.review.map(\.suggestion.checkIn) == [Self.drained, Self.calm])
        #expect(run.review.map(\.day) == ["2026-12-17", "2026-12-16"])
        #expect(run.review.map(\.title) == ["Long week", nil])
        #expect(stored(saved[1].id, in: journal) == saved[1])
        #expect(stored(saved[2].id, in: journal) == saved[2])

        // A medium answer is saved like a high one and not listed.
        let pizzaStored = try #require(stored(saved[5].id, in: journal))
        #expect(pizzaStored.extras == [Extra(kind: "mood", text: Self.calm.extra.text)])
        #expect(run.autoSaved.map(\.id).contains(saved[5].id))
        #expect(!run.review.map(\.id).contains(saved[5].id))
        #expect(run.autoSaved.count == 2)
    }

    /// Review focus 1: an entry edited between the list and the save is never overwritten. In the run the sure answer
    /// is skipped; on the review list Accept and Change are refused, the row says "Changed since. Skipped.", then goes.
    /// A deleted entry is skipped the same way.
    @Test func changedEntryIsSkipped() async throws {
        let (journal, saved) = try await journal([gym, tired, calm])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let held = inferrer.hold("gym")
        let run = make(journal, inferrer: inferrer)
        run.start()
        await held.arrived.wait()
        // An edit (another device's, pulled by a sync) reaches the store while the model reads the entry.
        var edited = saved[0]
        edited.body += "\nAnd a long lunch."
        let editStored = try await journal.repository.save(edited, original: saved[0])
        held.release.open()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 0, review: 2, skipped: 1))
        #expect(stored(saved[0].id, in: journal) == editStored)

        // Accept after an edit.
        var tiredEdit = saved[1]
        tiredEdit.title = "Long week, really"
        let tiredStored = try await journal.repository.save(tiredEdit, original: saved[1])
        let item = try #require(run.review.first { $0.id == saved[1].id })
        await run.accept(item)
        #expect(stored(saved[1].id, in: journal) == tiredStored)
        #expect(run.changedSince == [saved[1].id])
        #expect(run.review.contains { $0.id == saved[1].id })
        #expect(run.state == .finished(saved: 0, review: 1, skipped: 2))
        // A second tap on the row does nothing more.
        await run.accept(item)
        #expect(run.state == .finished(saved: 0, review: 1, skipped: 2))
        #expect(await eventually { !run.review.contains { $0.id == saved[1].id } })
        #expect(run.changedSince.isEmpty)

        // Change after a delete.
        let calmItem = try #require(run.review.first { $0.id == saved[2].id })
        try await journal.repository.delete(saved[2])
        await run.change(calmItem, to: Self.happy)
        #expect(stored(saved[2].id, in: journal) == nil)
        #expect(run.changedSince == [saved[2].id])
        #expect(run.state == .finished(saved: 0, review: 0, skipped: 3))
        #expect(await eventually { run.review.isEmpty })
        #expect(MoodSuggestionsCopy.changedSince == "Changed since. Skipped.")
    }

    /// An entry open in the editor is left alone: never sent to the model, never saved (also when the editor opens it
    /// while the model reads it), and Accept on its row is refused.
    @Test func openEntryIsSkipped() async throws {
        let (journal, saved) = try await journal([gym, tired, calm])
        defer { journal.cleanUp() }
        let open = OpenEntries()
        open.ids = [saved[2].id]
        let inferrer = TestInferrer()
        let held = inferrer.hold("gym")
        let run = make(journal, inferrer: inferrer, open: open)
        run.start()
        await held.arrived.wait()
        open.ids.insert(saved[0].id)
        held.release.open()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 0, review: 1, skipped: 2))
        #expect(inferrer.texts.count == 2)
        #expect(!inferrer.texts.contains { $0.contains("river") })
        #expect(stored(saved[0].id, in: journal) == saved[0])

        open.ids.insert(saved[1].id)
        let item = try #require(run.review.first)
        await run.accept(item)
        #expect(stored(saved[1].id, in: journal) == saved[1])
        #expect(run.changedSince == [saved[1].id])
        #expect(run.state == .finished(saved: 0, review: 0, skipped: 3))
    }

    /// Review focus 4: a model error skips its entry and the run goes on. The error's words are kept nowhere.
    @Test func modelErrorSkipsOneEntry() async throws {
        let (journal, saved) = try await journal([failing, gym, tired])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let run = make(journal, inferrer: inferrer)
        run.start()
        await run.runTask?.value
        #expect(inferrer.texts.count == 3)
        #expect(run.state == .finished(saved: 1, review: 1, skipped: 1))
        #expect(stored(saved[0].id, in: journal) == saved[0])
        #expect(stored(saved[1].id, in: journal)?.extras == [Self.happy.extra])
        #expect(run.review.map(\.id) == [saved[2].id])
        #expect(!String(describing: run.state).contains("words inside"))
    }

    /// Stop ends the run at once: the result so far shows, the screen may lock again, and the answer the model was
    /// working on is dropped (no save, no row, no more calls).
    @Test func cancelStopsAtOnce() async throws {
        let (journal, saved) = try await journal([gym, tired])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let awake = Awake()
        let held = inferrer.hold("gym")
        let run = make(journal, inferrer: inferrer, awake: awake)
        run.pageAppeared()
        run.start()
        await held.arrived.wait()
        let task = run.runTask
        #expect(run.queue.map(\.id) == [saved[1].id])
        run.cancel()
        #expect(run.state == .stopped(saved: 0, review: 0, left: 2))
        #expect(awake.calls == [true, false])
        #expect(run.runTask == nil)
        // The entries not read go at once, also while the model still works on one.
        #expect(run.queue.isEmpty)

        held.release.open()
        await task?.value
        #expect(inferrer.texts.count == 1)
        #expect(stored(saved[0].id, in: journal) == saved[0])
        #expect(run.review.isEmpty)
        #expect(run.state == .stopped(saved: 0, review: 0, left: 2))
        #expect(awake.calls == [true, false])
    }

    /// Start after Stop goes on: the review list and the counts stay, and the model reads only the entries not read
    /// yet (the one it was reading at Stop again). Start after a run that ended is a new run: the counts start again and
    /// every entry with no mood is read again.
    @Test(.timeLimit(.minutes(1))) func startAfterStopContinues() async throws {
        let reading = entry(
            "2026-12-15", title: "Reading", body: "A quiet evening at home with a novel by the window until late.")
        var first = tired
        first.day = "2026-12-18"
        var second = gym
        second.day = "2026-12-17"
        let (journal, saved) = try await journal([first, second, calm, reading])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let run = make(journal, inferrer: inferrer)
        let held = inferrer.hold("river")
        run.start()
        await held.arrived.wait()
        // Stop after 2 entries: tired is to check, gym is saved, the walk by the river is not read.
        run.cancel()
        #expect(run.state == .stopped(saved: 1, review: 1, left: 2))
        held.release.open()
        let row = try #require(run.review.first)
        #expect(row.id == saved[0].id)

        run.start()
        #expect(run.state == .running(done: 2, total: 4))
        await run.runTask?.value
        #expect(inferrer.texts.count == 5)
        #expect(inferrer.texts.suffix(2).map { $0.prefix(6) } == ["A slow", "Readin"])
        #expect(run.review.map(\.id) == [saved[0].id, saved[2].id, saved[3].id])
        #expect(run.review.first?.shown == row.shown)
        #expect(run.state == .finished(saved: 1, review: 3, skipped: 0))
        #expect(stored(saved[1].id, in: journal)?.extras == [Self.happy.extra])

        // A run that ended: Start is a new run over the entries with no mood.
        run.start()
        await run.runTask?.value
        #expect(inferrer.texts.count == 8)
        #expect(run.review.map(\.id) == [saved[0].id, saved[2].id, saved[3].id])
        #expect(run.state == .finished(saved: 0, review: 3, skipped: 0))
    }

    /// Stop starts a sync for what the run saved; a run that saved nothing starts none. The run's end syncs its own
    /// saves, and each Accept syncs.
    @Test(.timeLimit(.minutes(1))) func stopSyncsTheSaves() async throws {
        let (journal, saved) = try await journal([gym, tired, calm])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let syncs = Syncs()
        let run = make(journal, inferrer: inferrer, syncs: syncs)
        let held = inferrer.hold("tired")
        run.start()
        await held.arrived.wait()
        #expect(syncs.count == 0)
        run.cancel()
        #expect(stored(saved[0].id, in: journal)?.extras == [Self.happy.extra])
        #expect(syncs.count == 1)
        held.release.open()

        // Start goes on; this part saves nothing, so its end starts no sync.
        run.start()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 1, review: 2, skipped: 0))
        #expect(syncs.count == 1)
        await run.accept(try #require(run.review.first { $0.id == saved[1].id }))
        #expect(syncs.count == 2)

        // Stop with nothing saved: no sync.
        let again = inferrer.hold("river")
        run.start()
        await again.arrived.wait()
        run.cancel()
        again.release.open()
        #expect(run.state == .stopped(saved: 0, review: 0, left: 1))
        #expect(syncs.count == 2)
    }

    /// A save that ends after Stop counts for the stopped run, and starts its own sync (Stop's came before it).
    @Test(.timeLimit(.minutes(1))) func saveAfterStopSyncs() async throws {
        let (journal, saved) = try await journal([gym, tired])
        defer { journal.cleanUp() }
        let open = OpenEntries()
        let syncs = Syncs()
        var stopper: MoodSuggestionRun?
        var checks = 0
        // The second check of the gym entry is right before its save: Stop comes in then.
        open.checked = { id in
            guard id == saved[0].id else { return }
            checks += 1
            if checks == 2 { stopper?.cancel() }
        }
        let run = make(journal, inferrer: TestInferrer(), open: open, syncs: syncs)
        stopper = run
        run.start()
        await run.runTask?.value
        #expect(checks == 2)
        #expect(await eventually { syncs.count == 1 })
        #expect(stored(saved[0].id, in: journal)?.extras == [Self.happy.extra])
        #expect(run.state == .stopped(saved: 1, review: 0, left: 1))
    }

    /// The lock (`clear()`) never starts a sync, also for a save that ends after it.
    @Test(.timeLimit(.minutes(1))) func clearStartsNoSync() async throws {
        let (journal, saved) = try await journal([gym, tired, calm])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let syncs = Syncs()
        let run = make(journal, inferrer: inferrer, syncs: syncs)
        let held = inferrer.hold("tired")
        run.start()
        await held.arrived.wait()
        #expect(stored(saved[0].id, in: journal)?.extras == [Self.happy.extra])
        run.clear()
        held.release.open()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(syncs.count == 0)

        let (other, otherSaved) = try await self.journal([gym])
        defer { other.cleanUp() }
        let open = OpenEntries()
        let otherSyncs = Syncs()
        var stopper: MoodSuggestionRun?
        var checks = 0
        open.checked = { id in
            guard id == otherSaved[0].id else { return }
            checks += 1
            if checks == 2 { stopper?.clear() }
        }
        let locked = make(other, inferrer: TestInferrer(), open: open, syncs: otherSyncs)
        stopper = locked
        locked.start()
        await locked.runTask?.value
        try? await Task.sleep(for: .milliseconds(50))
        #expect(checks == 2)
        #expect(otherSyncs.count == 0)
        #expect(locked.state == .idle)
    }

    /// A Skip while stopped: Start goes on, and the skipped entry is not read again.
    @Test(.timeLimit(.minutes(1))) func skipWhileStoppedIsNotReadAgain() async throws {
        let (journal, saved) = try await journal([gym, tired, calm])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let run = make(journal, inferrer: inferrer)
        let held = inferrer.hold("river")
        run.start()
        await held.arrived.wait()
        run.cancel()
        held.release.open()
        #expect(run.state == .stopped(saved: 1, review: 1, left: 1))
        run.skip(try #require(run.review.first))
        #expect(run.state == .stopped(saved: 1, review: 0, left: 1))

        run.start()
        await run.runTask?.value
        #expect(inferrer.texts.count == 4)
        #expect(inferrer.texts.last?.hasPrefix("A slow walk") == true)
        #expect(run.review.map(\.id) == [saved[2].id])
        #expect(run.state == .finished(saved: 1, review: 1, skipped: 1))
    }

    /// The screen stays awake only while a run is active (its page shows): on at Start; off at the end, at Stop and at
    /// the lock. With Apple Intelligence off the run shows how to turn it on and does nothing else. After the lock
    /// nothing starts.
    @Test func keepAwakeOnlyWhileRunning() async throws {
        let (journal, _) = try await journal([gym, tired])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer(availability: .notEnabled)
        let awake = Awake()
        let run = make(journal, inferrer: inferrer, awake: awake)
        run.pageAppeared()
        let off = "Turn on Apple Intelligence in Settings › Apple Intelligence & Siri to suggest moods."
        run.refreshAvailability()
        #expect(run.state == .unavailable(off))
        run.start()
        #expect(run.state == .unavailable(off))
        #expect(awake.calls.isEmpty)
        #expect(inferrer.texts.isEmpty)
        inferrer.set(.available)
        run.refreshAvailability()
        #expect(run.state == .idle)

        var held = inferrer.hold("gym")
        run.start()
        await held.arrived.wait()
        #expect(awake.calls == [true])
        held.release.open()
        await run.runTask?.value
        #expect(awake.calls == [true, false])
        // A finished run stays as it is.
        run.refreshAvailability()
        #expect(run.state == .finished(saved: 1, review: 1, skipped: 0))

        held = inferrer.hold("tired")
        run.start()
        await held.arrived.wait()
        #expect(awake.calls == [true, false, true])
        run.cancel()
        #expect(awake.calls == [true, false, true, false])
        held.release.open()

        held = inferrer.hold("tired")
        run.start()
        await held.arrived.wait()
        run.clear()
        #expect(awake.calls == [true, false, true, false, true, false])
        #expect(run.state == .idle)
        held.release.open()

        run.start()
        run.refreshAvailability()
        #expect(run.state == .idle)
        #expect(awake.calls.count == 6)
    }

    /// The screen stays awake only while the suggestions page shows a run: off when the page goes (the run goes on), on
    /// again when the page comes back while the run still runs. A run with no page showing never keeps it awake.
    @Test(.timeLimit(.minutes(1))) func keepAwakeOnlyWhilePageShows() async throws {
        let (journal, _) = try await journal([gym, tired, calm])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let awake = Awake()
        let run = make(journal, inferrer: inferrer, awake: awake)
        run.pageAppeared()
        #expect(awake.calls.isEmpty)

        let held = inferrer.hold("tired")
        run.start()
        await held.arrived.wait()
        #expect(awake.calls == [true])
        run.pageDisappeared()
        #expect(run.isRunning)
        #expect(awake.calls == [true, false])
        run.pageAppeared()
        #expect(awake.calls == [true, false, true])
        run.pageDisappeared()
        #expect(awake.calls == [true, false, true, false])
        held.release.open()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 1, review: 2, skipped: 0))
        #expect(awake.calls == [true, false, true, false])

        // A new run while no page shows: the screen may lock; the page comes back while it runs: awake again.
        let again = inferrer.hold("river")
        run.start()
        await again.arrived.wait()
        #expect(awake.calls.count == 4)
        run.pageAppeared()
        #expect(awake.calls == [true, false, true, false, true])
        again.release.open()
        await run.runTask?.value
        #expect(awake.calls == [true, false, true, false, true, false])
    }

    /// A rerun builds the review list again from the entries as they are now: entries that got a mood (saved by the
    /// run, accepted, changed) are not read again; a skipped one is. With nothing left it ends at once, and the screen
    /// is never kept awake.
    @Test func rerunSkipsEntriesWithAMood() async throws {
        let (journal, saved) = try await journal([gym, tired, calm])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let awake = Awake()
        let run = make(journal, inferrer: inferrer, awake: awake)
        run.start()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 1, review: 2, skipped: 0))

        let tiredItem = try #require(run.review.first { $0.id == saved[1].id })
        await run.accept(tiredItem)
        #expect(stored(saved[1].id, in: journal)?.extras == [Extra(kind: "mood", text: "Drained · Work")])
        #expect(run.state == .finished(saved: 2, review: 1, skipped: 0))
        let calmItem = try #require(run.review.first { $0.id == saved[2].id })
        run.skip(calmItem)
        #expect(run.review.isEmpty)
        #expect(run.state == .finished(saved: 2, review: 0, skipped: 1))
        #expect(stored(saved[2].id, in: journal) == saved[2])

        run.start()
        await run.runTask?.value
        #expect(inferrer.texts.count == 4)
        #expect(inferrer.texts.last?.hasPrefix("A slow walk") == true)
        #expect(run.state == .finished(saved: 0, review: 1, skipped: 0))
        let again = try #require(run.review.first)
        #expect(again.id == saved[2].id)

        // Change: the check-in from the mood sheet is saved instead of the suggestion.
        await run.change(again, to: Self.happy)
        #expect(stored(saved[2].id, in: journal)?.extras == [Extra(kind: "mood", text: "Happy · Fitness")])
        #expect(run.state == .finished(saved: 1, review: 0, skipped: 0))

        let calls = awake.calls
        run.start()
        #expect(run.state == .nothingToRead)
        #expect(awake.calls == calls)
        #expect(inferrer.texts.count == 4)
    }

    // MARK: The reading sheet

    /// The reading sheet shows the entry as the journal holds it now, and offers Accept, Change and Skip while it is
    /// still as listed; each answer is the review list's. An entry edited while the sheet shows gets no buttons: its
    /// row says so ("Changed since. Skipped."), counts as skipped, then goes, and nothing is written.
    @Test func readingSheetAnswers() async throws {
        let walk = entry("2026-12-11", title: "Walk", body: "A long walk by the sea in the late afternoon with nobody else.")
        let (journal, saved) = try await journal([tired, calm, walk, dinnerOut])
        defer { journal.cleanUp() }
        let syncs = Syncs()
        let run = make(journal, inferrer: TestInferrer(), syncs: syncs)
        run.start()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 0, review: 4, skipped: 0))
        #expect(run.autoSaved.isEmpty)
        for item in run.review {
            #expect(run.entry(item.id) == item.shown)
            #expect(run.isUnchanged(item))
        }
        let rows = run.review

        // Accept.
        await run.accept(rows[0])
        #expect(stored(saved[0].id, in: journal)?.extras == [Self.drained.extra])
        #expect(!run.isUnchanged(rows[0]))
        // Change: the mood sheet's check-in.
        await run.change(rows[1], to: Self.happy)
        #expect(stored(saved[1].id, in: journal)?.extras == [Self.happy.extra])
        // Skip: nothing written.
        run.skip(rows[2])
        #expect(stored(saved[2].id, in: journal) == saved[2])
        #expect(run.review.map(\.id) == [saved[3].id])
        #expect(run.state == .finished(saved: 2, review: 1, skipped: 1))
        #expect(syncs.count == 2)

        // A row whose entry is as listed is not marked.
        let last = rows[3]
        run.noteChanged(last)
        #expect(run.changedSince.isEmpty)
        // An edit while the sheet shows: the sheet reads the new version and offers no buttons.
        var edited = last.shown
        edited.title = "Dinner out, again"
        let editStored = try await journal.repository.save(edited, original: last.shown)
        #expect(run.entry(last.id) == editStored)
        #expect(!run.isUnchanged(last))
        run.noteChanged(last)
        #expect(run.changedSince == [last.id])
        #expect(run.state == .finished(saved: 2, review: 0, skipped: 2))
        // The row's own Accept does nothing now.
        await run.accept(last)
        #expect(stored(last.id, in: journal) == editStored)
        #expect(run.state == .finished(saved: 2, review: 0, skipped: 2))
        #expect(await eventually { run.review.isEmpty })
        #expect(run.changedSince.isEmpty)
        #expect(syncs.count == 2)
    }

    // MARK: Saved automatically

    /// The saved list holds exactly the entries this run saved without review, each as the run saved it: not the rows to
    /// check, not an entry skipped (a model error, changed while the model read it), not one with a mood already. Stop
    /// and Start keep it; a new run starts a new one.
    @Test(.timeLimit(.minutes(1))) func savedListHoldsTheRunsDirectSaves() async throws {
        let (journal, saved) = try await journal([failing, gym, tired, calm, withMood, eveningGym])
        defer { journal.cleanUp() }
        let inferrer = TestInferrer()
        let run = make(journal, inferrer: inferrer)
        let stop = inferrer.hold("tired")
        run.start()
        await stop.arrived.wait()
        #expect(run.autoSaved.map(\.id) == [saved[1].id])
        run.cancel()
        stop.release.open()
        #expect(run.autoSaved.map(\.id) == [saved[1].id])

        // Start goes on. The evening gym entry changes while the model reads it: skipped, not listed.
        let held = inferrer.hold("Back to the gym")
        run.start()
        await held.arrived.wait()
        var edited = saved[5]
        edited.body += " And a swim."
        let editStored = try await journal.repository.save(edited, original: saved[5])
        held.release.open()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 1, review: 2, skipped: 2))
        #expect(stored(saved[5].id, in: journal) == editStored)

        let item = try #require(run.autoSaved.first)
        #expect(run.autoSaved.count == 1)
        #expect(item.id == saved[1].id)
        #expect(item.day == "2026-12-18")
        #expect(item.title == "Morning")
        #expect(item.checkIn == Self.happy)
        #expect(item.saved == stored(saved[1].id, in: journal))
        var expected = try #require(
            MoodBackfill.applying(MoodSuggestion(checkIn: Self.happy, confidence: .high), to: saved[1]))
        expected.updatedAt = item.saved.updatedAt
        #expect(item.saved == expected)
        #expect(run.isUnchanged(item))
        #expect(run.entry(item.id) == item.saved)
        #expect(Set(run.review.map(\.id)).isDisjoint(with: run.autoSaved.map(\.id)))

        // A new run: only its own saves (the edited evening gym entry, read again).
        run.start()
        await run.runTask?.value
        #expect(run.autoSaved.map(\.id) == [saved[5].id])
        #expect(run.autoSaved.first?.saved.body == editStored.body)
    }

    /// Undo takes away the mood extra the run added and nothing else: every other extra, the photos, the place, the
    /// text and every other field stay as they were before the run. The entry counts as skipped, a sync starts, the row
    /// goes, and a second Undo does nothing. A rerun reads the entry again.
    @Test func undoRemovesOnlyTheRunsMood() async throws {
        let (journal, saved) = try await journal([richGym, dinnerOut])
        defer { journal.cleanUp() }
        let syncs = Syncs()
        let run = make(journal, inferrer: TestInferrer(), syncs: syncs)
        run.start()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 1, review: 1, skipped: 0))
        let item = try #require(run.autoSaved.first)
        #expect(item.saved.extras == saved[0].extras + [Self.happy.extra])
        let syncsBefore = syncs.count

        await run.undo(item)
        let undone = try #require(stored(saved[0].id, in: journal))
        var expected = saved[0]
        expected.updatedAt = undone.updatedAt
        #expect(undone == expected)
        #expect(undone.extras == saved[0].extras)
        #expect(undone.media == saved[0].media)
        #expect(undone.places == saved[0].places)
        #expect(run.autoSaved.isEmpty)
        #expect(run.changedSince.isEmpty)
        #expect(run.state == .finished(saved: 0, review: 1, skipped: 1))
        #expect(syncs.count == syncsBefore + 1)
        // The other entry stays as it is.
        #expect(stored(saved[1].id, in: journal) == saved[1])

        await run.undo(item)
        #expect(stored(saved[0].id, in: journal) == undone)
        #expect(syncs.count == syncsBefore + 1)
        #expect(MoodSuggestionRun.removingMood(Self.happy, from: saved[0]) == nil)

        // The entry has no mood again: a new run reads it.
        run.start()
        await run.runTask?.value
        #expect(run.autoSaved.map(\.id) == [saved[0].id])
    }

    /// Change puts the mood sheet's check-in in place of the run's mood extra (nothing else changes; the row goes; it
    /// still counts as saved). Keep takes the row away and writes nothing.
    @Test func changeAndKeepTheRunsMood() async throws {
        let (journal, saved) = try await journal([richGym, eveningGym])
        defer { journal.cleanUp() }
        let syncs = Syncs()
        let run = make(journal, inferrer: TestInferrer(), syncs: syncs)
        run.start()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 2, review: 0, skipped: 0))
        #expect(run.autoSaved.map(\.id) == [saved[0].id, saved[1].id])
        let syncsBefore = syncs.count

        await run.change(run.autoSaved[0], to: Self.calm)
        let changed = try #require(stored(saved[0].id, in: journal))
        var expected = saved[0]
        expected.extras.append(Self.calm.extra)
        expected.updatedAt = changed.updatedAt
        #expect(changed == expected)
        #expect(run.autoSaved.map(\.id) == [saved[1].id])
        #expect(run.state == .finished(saved: 2, review: 0, skipped: 0))
        #expect(syncs.count == syncsBefore + 1)

        let other = run.autoSaved[0]
        run.keep(other)
        #expect(run.autoSaved.isEmpty)
        #expect(stored(other.id, in: journal) == other.saved)
        #expect(syncs.count == syncsBefore + 1)
        #expect(run.state == .finished(saved: 2, review: 0, skipped: 0))
    }

    /// Undo and Change on an entry changed since the run saved it (edited, deleted, or open in the editor) write
    /// nothing: the row says so, then goes. The reading sheet offers no buttons for it, and marks it itself.
    @Test func undoOrChangeOnAChangedEntryWritesNothing() async throws {
        let (journal, saved) = try await journal([gym, richGym, eveningGym, short])
        defer { journal.cleanUp() }
        let open = OpenEntries()
        let syncs = Syncs()
        let run = make(journal, inferrer: TestInferrer(), open: open, syncs: syncs)
        run.start()
        await run.runTask?.value
        #expect(run.autoSaved.map(\.id) == [saved[0].id, saved[1].id, saved[2].id])
        let (first, second, third) = (run.autoSaved[0], run.autoSaved[1], run.autoSaved[2])
        let syncsBefore = syncs.count

        // Edited after the run saved the mood (here, or on another device and pulled by a sync).
        var edited = first.saved
        edited.body += "\nAnd a long lunch."
        let editStored = try await journal.repository.save(edited, original: first.saved)
        #expect(!run.isUnchanged(first))
        #expect(run.entry(first.id) == editStored)
        await run.undo(first)
        #expect(stored(first.id, in: journal) == editStored)
        #expect(run.changedSince == [first.id])
        await run.change(first, to: Self.calm)
        #expect(stored(first.id, in: journal) == editStored)

        // Deleted.
        try await journal.repository.delete(second.saved)
        #expect(!run.isUnchanged(second))
        await run.change(second, to: Self.calm)
        #expect(stored(second.id, in: journal) == nil)
        #expect(run.changedSince == [first.id, second.id])

        // Open in the editor.
        open.ids.insert(third.id)
        await run.undo(third)
        #expect(stored(third.id, in: journal) == third.saved)
        #expect(run.changedSince == [first.id, second.id, third.id])

        #expect(syncs.count == syncsBefore)
        #expect(run.state == .finished(saved: 3, review: 0, skipped: 0))
        #expect(await eventually { run.autoSaved.isEmpty })
        #expect(run.changedSince.isEmpty)

        // The reading sheet finds a saved row's entry changed: the row says so, then goes; nothing written.
        let (other, otherSaved) = try await self.journal([gym])
        defer { other.cleanUp() }
        let otherRun = make(other, inferrer: TestInferrer())
        otherRun.start()
        await otherRun.runTask?.value
        let item = try #require(otherRun.autoSaved.first)
        otherRun.noteChanged(item)
        #expect(otherRun.changedSince.isEmpty)
        var changed = item.saved
        changed.title = "Morning, later"
        let changedStored = try await other.repository.save(changed, original: item.saved)
        otherRun.noteChanged(item)
        #expect(otherRun.changedSince == [otherSaved[0].id])
        #expect(stored(item.id, in: other) == changedStored)
        #expect(await eventually { otherRun.autoSaved.isEmpty })
    }

    /// The lock (`clear()`) empties both lists (also for a page and a sheet that still hold the run): nothing is shown,
    /// and no Accept, Undo, Change or Keep from a row still on screen writes anything.
    @Test func clearEmptiesBothLists() async throws {
        let (journal, saved) = try await journal([gym, tired])
        defer { journal.cleanUp() }
        let syncs = Syncs()
        let run = make(journal, inferrer: TestInferrer(), syncs: syncs)
        run.start()
        await run.runTask?.value
        let savedItem = try #require(run.autoSaved.first)
        let reviewItem = try #require(run.review.first)
        #expect(savedItem.id == saved[0].id)
        #expect(reviewItem.id == saved[1].id)
        #expect(!run.isCleared)
        let syncsBefore = syncs.count

        run.clear()
        #expect(run.isCleared)
        #expect(run.review.isEmpty)
        #expect(run.autoSaved.isEmpty)
        #expect(run.changedSince.isEmpty)
        #expect(run.repository == nil)
        #expect(run.entry(savedItem.id) == nil)
        #expect(!run.isUnchanged(savedItem))
        #expect(!run.isUnchanged(reviewItem))

        await run.undo(savedItem)
        await run.change(savedItem, to: Self.calm)
        run.keep(savedItem)
        await run.accept(reviewItem)
        await run.change(reviewItem, to: Self.calm)
        run.noteChanged(savedItem)
        #expect(stored(savedItem.id, in: journal) == savedItem.saved)
        #expect(stored(reviewItem.id, in: journal) == reviewItem.shown)
        #expect(run.autoSaved.isEmpty)
        #expect(run.review.isEmpty)
        #expect(syncs.count == syncsBefore)
    }

    // MARK: Privacy and the lock

    /// Review focus 2: the lock during a run stops it at once. No more model calls, no more saves, the review list is
    /// empty (also for a page that still holds the run), the screen may lock again, and the app drops the run.
    @Test func lockStopsTheRun() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let awake = Awake()
        let model = rig.model(inferrer: inferrer, awake: awake)
        #expect(model.moodSuggestions == nil)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        // Read newest day first: gym (saved), tired (to check), pool (held, then sure).
        let gymSaved = try await repository.save(gym, original: nil)
        let tiredSaved = try await repository.save(tired, original: nil)
        var poolEntry = calm
        poolEntry.body = "The pool in the morning, then the gym, and a long nap after it."
        let poolSaved = try await repository.save(poolEntry, original: nil)
        let held = inferrer.hold("pool")
        let run = try #require(model.moodSuggestions)
        run.pageAppeared()
        run.start()
        await held.arrived.wait()
        #expect(awake.isOn)
        #expect(run.review.map(\.id) == [tiredSaved.id])
        #expect(run.autoSaved.map(\.id) == [gymSaved.id])
        #expect(repository.entries.first { $0.id == gymSaved.id }?.extras == [Self.happy.extra])
        let task = run.runTask

        model.lockNow()
        #expect(model.moodSuggestions == nil)
        #expect(run.queue.isEmpty)
        #expect(run.review.isEmpty)
        #expect(run.autoSaved.isEmpty)
        #expect(run.isCleared)
        #expect(run.state == .idle)
        #expect(!awake.isOn)
        held.release.open()
        await task?.value
        #expect(inferrer.texts.count == 3)
        #expect(run.review.isEmpty)
        #expect(run.state == .idle)
        #expect(!awake.isOn)

        // The held answer was never saved; the one before the lock was.
        await model.unlock()
        let reopened = try #require(model.repository)
        #expect(reopened.entries.first { $0.id == poolSaved.id }?.extras == [])
        #expect(reopened.entries.first { $0.id == gymSaved.id }?.extras == [Self.happy.extra])
        // A new unlock makes a new run.
        let next = try #require(model.moodSuggestions)
        #expect(next !== run)
        #expect(next.state == .idle)
        #expect(inferrer.texts.count == 3)
    }

    /// The iPhone locks while the editor has text to save: the run stops and the Done line's question is cancelled at
    /// once, before the lock waits for the draft's save (as the microphone does). Nothing the model answers after that
    /// is saved.
    @Test(.timeLimit(.minutes(1))) func deviceLockStopsMoodWorkBeforeTheSave() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let awake = Awake()
        let model = rig.model(inferrer: inferrer, awake: awake, backgroundTime: HeldTime())
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let gymSaved = try await repository.save(gym, original: nil)
        _ = try await repository.save(tired, original: nil)
        let run = try #require(model.moodSuggestions)
        run.pageAppeared()
        let held = inferrer.hold("gym")
        run.start()
        await held.arrived.wait()
        #expect(awake.isOn)

        // Done on one entry (its question waits on the model) while another editor has text to save.
        let services = model.editorServices()
        let finished = try #require(model.openEditor(entry: nil))
        finished.text = "A long swim in the sea and a nap in the shade after it."
        let open = try #require(model.openEditor(entry: nil))
        open.text = "Still writing this one."
        let question = inferrer.hold("swim")
        #expect(await services.finish(finished) == .saved)
        await question.arrived.wait()
        let doneTask = try #require(model.moodDoneTask)

        model.deviceWillLock()
        #expect(model.pendingLock != nil)
        #expect(!run.isRunning)
        #expect(!awake.isOn)
        #expect(model.moodDoneTask == nil)
        #expect(doneTask.isCancelled)

        held.release.open()
        question.release.open()
        await model.pendingLock?.value
        #expect(model.screen == .locked)
        #expect(model.moodDoneLine == nil)
        #expect(inferrer.texts.count == 2)
        await model.unlock()
        #expect(model.repository?.entries.first { $0.id == gymSaved.id }?.extras == [])
    }

    /// No mood model: no run (no "Suggest moods").
    @Test func noRunWithoutAModel() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model(inferrer: nil, awake: Awake())
        await model.unlock()
        #expect(model.repository != nil)
        #expect(model.moodSuggestions == nil)
    }

    /// The run, its review list and the model's answers live in memory only: a whole run (with Accept, Change, Skip,
    /// a rerun, Stop and the lock) adds or changes no file outside the journal's store and no UserDefaults key.
    @Test func nothingOnDisk() async throws {
        let (journal, saved) = try await journal([gym, tired, calm, failing])
        defer { journal.cleanUp() }
        let store = journal.folder.url.resolvingSymlinksInPath().path
        let filesBefore = Self.files(excluding: store)
        let defaultsBefore = Self.defaults()

        let inferrer = TestInferrer()
        let run = make(journal, inferrer: inferrer)
        run.refreshAvailability()
        run.start()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 1, review: 2, skipped: 1))
        await run.undo(try #require(run.autoSaved.first))
        let tiredItem = try #require(run.review.first { $0.id == saved[1].id })
        await run.change(tiredItem, to: Self.calm)
        let calmItem = try #require(run.review.first { $0.id == saved[2].id })
        run.skip(calmItem)
        let held = inferrer.hold("river")
        run.start()
        await held.arrived.wait()
        run.cancel()
        held.release.open()
        run.start()
        await run.runTask?.value
        let item = try #require(run.review.first)
        await run.accept(item)
        // The rerun saved the gym entry again: Change it.
        await run.change(try #require(run.autoSaved.first), to: Self.calm)
        #expect(stored(saved[0].id, in: journal)?.extras == [Self.calm.extra])
        run.clear()
        try? await Task.sleep(for: .milliseconds(100))

        let changed = Self.files(excluding: store).filter { filesBefore[$0.key] != $0.value }.map(\.key)
        #expect(changed.isEmpty, "\(changed)")
        let defaultsAfter = Self.defaults()
        let changedKeys = defaultsAfter.keys.filter { defaultsBefore[$0] != defaultsAfter[$0] }
        #expect(changedKeys.isEmpty, "\(changedKeys)")
    }

    /// No Apple Health write: not for a sure answer the run saves, not for Accept, not for Change, also with "Save moods
    /// to Apple Health" on.
    @Test func noHealthWrite() async throws {
        var rig = try Rig()
        defer { rig.cleanUp() }
        rig.config.moodToHealth = true
        let writer = FakeMoodWriter()
        let model = rig.model(inferrer: TestInferrer(), awake: Awake(), moodWriter: writer)
        await model.unlock()
        await model.syncTask?.value
        #expect(model.canSaveMoodsToHealth)
        let repository = try #require(model.repository)
        _ = try await repository.save(gym, original: nil)
        let tiredEntry = try await repository.save(tired, original: nil)
        let calmEntry = try await repository.save(calm, original: nil)
        let run = try #require(model.moodSuggestions)
        run.start()
        await run.runTask?.value
        #expect(run.state == .finished(saved: 1, review: 2, skipped: 0))
        await run.accept(try #require(run.review.first { $0.id == tiredEntry.id }))
        await run.change(try #require(run.review.first { $0.id == calmEntry.id }), to: Self.happy)
        #expect(run.state == .finished(saved: 3, review: 0, skipped: 0))
        #expect(repository.entries.allSatisfy { $0.extras.contains { $0.kind == "mood" } })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(writer.saves.isEmpty)
    }

    @Test func suggestionsCopy() {
        #expect(
            MoodSuggestionsCopy.intro
                == "OpenJournal reads entries with no mood on this iPhone and suggests one. Most are saved; you check the unclear ones. Nothing leaves this iPhone."
        )
        #expect(MoodSuggestionsCopy.reading(done: 3, total: 10) == "Reading 3 of 10…")
        #expect(MoodSuggestionsCopy.summary(saved: 4, review: 2, skipped: 1) == "4 saved · 2 to check · 1 skipped")
        #expect(
            MoodSuggestionsCopy.stoppedSummary(saved: 2, review: 1, left: 5)
                == "Stopped · 2 saved · 1 to check · 5 not read")
        #expect(MoodSuggestionsCopy.nothingToRead == "Every entry has a mood.")
        #expect(MoodSuggestionsCopy.changedSince == "Changed since. Skipped.")
        #expect(MoodSuggestionsCopy.changedAfter == "This entry changed after the suggestion.")
        #expect(MoodSuggestionsCopy.read == "Read")
        #expect(MoodSuggestionsCopy.toCheck == "To check")
        #expect(MoodSuggestionsCopy.savedAutomatically == "Saved automatically")
        #expect(MoodSuggestionsCopy.suggestedMood == "Suggested mood")
        #expect(MoodSuggestionsCopy.keep == "Keep")
        #expect(MoodSuggestionsCopy.undo == "Undo")
    }

    // MARK: Helpers

    /// A set-up app on an in-memory server with fake notifications and marker, no Health or calendars, `inferrer` as
    /// its mood model and `awake` for the screen lock.
    private struct Rig {
        let vault = MemoryVault()
        let api = InMemoryJournalAPI()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoodSuggestionRunTests-\(UUID().uuidString)", isDirectory: true)
        var config: AppConfig
        let notifications = FakeNotifications()
        let marker = HabitMarker.temporary()

        init() throws {
            config = AppConfig(defaults: UserDefaults(suiteName: "MoodSuggestionRunTests-\(UUID().uuidString)")!)
            config.serverURL = URL(string: "https://journal.example.test")
            config.immichURL = URL(string: "https://immich.example.test")
            try vault.storeJournalKey(.generate())
            try vault.store("token", for: .deviceToken)
            try vault.store("immich", for: .immichAPIKey)
        }

        @MainActor func model(
            inferrer: (any MoodInferring)?, awake: Awake, moodWriter: (any MoodHealthWriting)? = nil,
            backgroundTime: (any BackgroundTime)? = nil
        ) -> AppModel {
            let api = api
            return AppModel(
                vault: vault, config: config, storeDirectory: directory, makeAPI: { _, _ in api },
                makeKeyringServer: { _, _ in api }, backgroundTime: backgroundTime, biometryLockedOut: { false },
                notificationCenter: NotificationCenter(), notifications: notifications, marker: marker, health: nil,
                calendarEvents: nil, dayPlaces: nil, moodWriter: moodWriter, transcriber: nil, moodInferrer: inferrer,
                keepAwake: { awake.calls.append($0) })
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }

    /// Every file in this app's container (the test host's), outside `excluded`: its size and modification date.
    /// Files of other test suites that run at the same time are left out: their own folders and UserDefaults suites,
    /// named "<Suite>Tests-<UUID>" (`isOtherTestRig`).
    private static func files(excluding excluded: String) -> [String: String] {
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var result: [String: String] = [:]
        guard let walk = FileManager.default.enumerator(at: home, includingPropertiesForKeys: keys) else {
            return result
        }
        for case let url as URL in walk {
            let path = url.resolvingSymlinksInPath().path
            guard !path.hasPrefix(excluded), !isOtherTestRig(path),
                let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true
            else { continue }
            result[path] = "\(values.fileSize ?? -1) \(values.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }
        return result
    }

    /// A path in a test rig's own folder or UserDefaults suite ("AppModelTests-<UUID>/…",
    /// "AddressesModelTests-<UUID>.plist"), never the app's.
    private static func isOtherTestRig(_ path: String) -> Bool {
        path.split(separator: "/").contains { component in
            component.wholeMatch(of: /[A-Za-z]+Tests-[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}.*/) != nil
        }
    }

    /// Every key of the standard UserDefaults, with its value as text.
    private static func defaults() -> [String: String] {
        UserDefaults.standard.dictionaryRepresentation().mapValues { "\($0)" }
    }
}
