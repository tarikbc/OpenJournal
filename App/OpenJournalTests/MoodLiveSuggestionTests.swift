import Foundation
import OpenJournalCore
import Synchronization
import Testing
@testable import OpenJournal

/// Mood suggestions while writing. The editor's mood sheet asks Apple's on-device model about an entry with no mood and
/// enough text, and picks its answer (Save is the user's own check-in). After Done the timeline offers the model's mood
/// once per entry per unlock ("Add mood: …?"): Done never waits for the model, Add saves over the entry as Done saved
/// it and never writes to Apple Health, and the lock clears what was offered. Every test uses a fake model, never Apple
/// Intelligence.
@MainActor
struct MoodLiveSuggestionTests {
    // MARK: Fakes

    /// Answers by keyword: "error" throws, "gym" Happy · Fitness (high), "tired" Drained · Work (medium), anything else
    /// Calm (low). It records every text it reads, and can hold calls until they are released (one hold per call, in
    /// order). A held call records it when its task is cancelled, then still waits for its release (as a model that
    /// does not stop at once).
    private final class TestInferrer: MoodInferring {
        private struct ModelError: Error {}

        private struct State {
            var availability: MoodInferenceAvailability
            var texts: [String] = []
            var holds: [(arrived: TestGate, release: TestGate)] = []
            var cancelled: [String] = []
        }

        private let state: Mutex<State>

        init(availability: MoodInferenceAvailability = .available) {
            state = Mutex(State(availability: availability))
        }

        /// Every text the model read, in order.
        var texts: [String] { state.withLock { $0.texts } }
        /// The texts of the held calls whose task was cancelled, in order.
        var cancelled: [String] { state.withLock { $0.cancelled } }

        func set(_ availability: MoodInferenceAvailability) {
            state.withLock { $0.availability = availability }
        }

        /// The next call without a hold opens `arrived`, then waits for `release`.
        func holdNext() -> (arrived: TestGate, release: TestGate) {
            let hold = (arrived: TestGate(), release: TestGate())
            state.withLock { $0.holds.append(hold) }
            return hold
        }

        func availability() -> MoodInferenceAvailability {
            state.withLock { $0.availability }
        }

        func suggest(for text: String) async throws -> MoodSuggestion {
            let hold = state.withLock { state -> (arrived: TestGate, release: TestGate)? in
                state.texts.append(text)
                return state.holds.isEmpty ? nil : state.holds.removeFirst()
            }
            if let hold {
                hold.arrived.open()
                await withTaskCancellationHandler {
                    await hold.release.wait()
                } onCancel: {
                    self.markCancelled(text)
                }
            }
            if text.contains("error") { throw ModelError() }
            if text.contains("gym") { return MoodSuggestion(checkIn: MoodLiveSuggestionTests.happy, confidence: .high) }
            if text.contains("tired") {
                return MoodSuggestion(checkIn: MoodLiveSuggestionTests.drained, confidence: .medium)
            }
            return MoodSuggestion(checkIn: MoodLiveSuggestionTests.calm, confidence: .low)
        }

        private func markCancelled(_ text: String) {
            state.withLock { $0.cancelled.append(text) }
        }
    }

    /// Apple Health's State of Mind writes.
    private final class FakeMoodWriter: MoodHealthWriting {
        private struct State {
            var saves: [MoodCheckIn] = []
            var requests = 0
        }

        private let state = Mutex(State())
        var saves: [MoodCheckIn] { state.withLock { $0.saves } }
        var requests: Int { state.withLock { $0.requests } }
        func writeStatus() -> MoodWriteStatus { .allowed }
        func requestWrite() async -> MoodWriteStatus {
            state.withLock { $0.requests += 1 }
            return .allowed
        }
        func save(_ checkIn: MoodCheckIn, at date: Date) async throws { state.withLock { $0.saves.append(checkIn) } }
    }

    // MARK: Texts

    nonisolated static let happy = MoodCheckIn(valence: .pleasant, labels: [.happy], associations: [.fitness])
    nonisolated static let drained = MoodCheckIn(
        valence: .slightlyUnpleasant, labels: [.drained], associations: [.work])
    nonisolated static let calm = MoodCheckIn(valence: .neutral, labels: [.calm])

    /// The model is sure: Happy · Fitness.
    nonisolated static let gymText = "Went to the gym before work and felt strong all day long."
    /// Drained · Work.
    nonisolated static let tiredText = "So tired after the meetings that ran late again at the office."
    /// The model fails on it.
    nonisolated static let errorText = "This one makes the model fail with an error about the words inside."

    // MARK: The mood sheet

    /// The editor's Mood on an entry with no mood and enough text: the sheet says it is suggesting, then picks the
    /// model's mood (valence, words, impacts). The user can change it; a pick made while the model reads stays. Save is
    /// the user's own check-in (Phase B): Done writes it to Apple Health when the switch is on, and shows no Done line.
    @Test func sheetPreselectsTheSuggestion() async throws {
        let sheet = MoodSheetModel(current: nil) { MoodSuggestion(checkIn: Self.drained, confidence: .medium) }
        #expect(sheet.isSuggesting)
        #expect(sheet.result == MoodCheckIn(valence: .neutral))
        await sheet.suggest()
        #expect(!sheet.isSuggesting)
        #expect(sheet.result == Self.drained)
        #expect(!sheet.hasMood)
        #expect(sheet.hasChanges)
        sheet.toggle(.stressed)
        #expect(sheet.result.extra.text == "Drained, Stressed · Work")

        // A word picked while the model reads: the answer does not replace it.
        let picked = MoodSheetModel(current: nil) { MoodSuggestion(checkIn: Self.drained, confidence: .high) }
        picked.toggle(.calm)
        await picked.suggest()
        #expect(!picked.isSuggesting)
        #expect(picked.result == MoodCheckIn(valence: .neutral, labels: [.calm]))

        // The entry's own mood: nothing is asked.
        let counter = TestInferrer()
        let own = MoodSheetModel(current: Self.calm) { try? await counter.suggest(for: Self.gymText) }
        #expect(!own.isSuggesting)
        await own.suggest()
        #expect(counter.texts.isEmpty)
        #expect(own.result == Self.calm)

        // In the editor.
        var rig = try Rig()
        defer { rig.cleanUp() }
        rig.config.moodToHealth = true
        let writer = FakeMoodWriter()
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer, moodWriter: writer)
        await model.unlock()
        await model.syncTask?.value
        let draft = try #require(model.openEditor(entry: nil))
        let services = model.editorServices()

        // Too little text: the sheet opens empty and asks nothing.
        draft.text = "Gym."
        let short = services.moodSheet(for: draft)
        #expect(!short.isSuggesting)
        await short.suggest()
        #expect(inferrer.texts.isEmpty)

        // The day's default title is not read.
        draft.text = Self.gymText
        let open = services.moodSheet(for: draft)
        #expect(open.isSuggesting)
        await open.suggest()
        #expect(inferrer.texts == [Self.gymText])
        #expect(open.result == Self.happy)

        draft.setMood(open.result)
        #expect(await services.finish(draft) == .saved)
        await model.moodDoneTask?.value
        #expect(writer.saves == [Self.happy])
        #expect(model.repository?.entries.first?.extras == [Self.happy.extra])
        #expect(model.moodDoneLine == nil)
        // The sheet showed the suggestion: the entry counts as offered.
        #expect(model.offeredMoodEntries == [draft.entryID])
        #expect(inferrer.texts.count == 1)

        // The entry has a mood now: the sheet opens on it and asks nothing.
        let again = services.moodSheet(for: draft)
        #expect(again.hasMood)
        #expect(!again.isSuggesting)
    }

    /// The mood sheet showed the model's mood: the entry counts as offered, so Done asks nothing more and shows no line,
    /// also when the sheet was cancelled. A sheet whose answer did not show (a word picked first) does not count.
    @Test func sheetSuggestionCountsAsOffered() async throws {
        var shown = 0
        let sheet = MoodSheetModel(
            current: nil, suggestion: { MoodSuggestion(checkIn: Self.happy, confidence: .high) },
            onSuggestionShown: { shown += 1 })
        await sheet.suggest()
        #expect(sheet.result == Self.happy)
        #expect(shown == 1)
        let picked = MoodSheetModel(
            current: nil, suggestion: { MoodSuggestion(checkIn: Self.happy, confidence: .high) },
            onSuggestionShown: { shown += 1 })
        picked.toggle(.calm)
        await picked.suggest()
        #expect(shown == 1)
        let empty = MoodSheetModel(current: nil, suggestion: { nil }, onSuggestionShown: { shown += 1 })
        await empty.suggest()
        #expect(shown == 1)

        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer)
        await model.unlock()
        await model.syncTask?.value
        let services = model.editorServices()

        // The sheet shows the suggestion, then Cancel: no mood, and Done asks nothing more.
        let draft = try #require(model.openEditor(entry: nil))
        draft.text = Self.gymText
        let open = services.moodSheet(for: draft)
        await open.suggest()
        #expect(open.result == Self.happy)
        #expect(model.offeredMoodEntries == [draft.entryID])
        #expect(await services.finish(draft) == .saved)
        model.editorClosed(draft)
        #expect(model.moodDoneTask == nil)
        #expect(model.moodDoneLine == nil)
        #expect(inferrer.texts == [Self.gymText])
        #expect(model.repository?.entries.first { $0.id == draft.entryID }?.extras == [])

        // A word picked before the answer came: the suggestion did not show, so Done offers the line.
        let other = try #require(model.openEditor(entry: nil))
        other.text = Self.tiredText
        let otherSheet = services.moodSheet(for: other)
        otherSheet.toggle(.calm)
        await otherSheet.suggest()
        #expect(model.offeredMoodEntries == [draft.entryID])
        #expect(await services.finish(other) == .saved)
        model.editorClosed(other)
        await model.moodDoneTask?.value
        #expect(model.moodDoneLine?.text == "Add mood: Drained · Work?")
        #expect(model.offeredMoodEntries == [draft.entryID, other.entryID])
    }

    /// Apple Intelligence off: the sheet opens empty with no message, nothing is asked, and Done shows no line. A model
    /// error leaves the sheet empty too, with no message. No mood model: the same.
    @Test func sheetStaysEmptyWhenUnavailable() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer(availability: .notEnabled)
        let model = rig.model(inferrer: inferrer)
        await model.unlock()
        await model.syncTask?.value
        let services = model.editorServices()
        let draft = try #require(model.openEditor(entry: nil))
        draft.text = Self.gymText
        let sheet = services.moodSheet(for: draft)
        #expect(!sheet.isSuggesting)
        await sheet.suggest()
        #expect(sheet.result == MoodCheckIn(valence: .neutral))
        #expect(inferrer.texts.isEmpty)

        #expect(await services.finish(draft) == .saved)
        model.editorClosed(draft)
        #expect(model.moodDoneTask == nil)
        #expect(model.moodDoneLine == nil)
        #expect(model.offeredMoodEntries.isEmpty)
        #expect(inferrer.texts.isEmpty)

        // A model error: the sheet stops suggesting and stays empty; after Done no line shows and nothing is said.
        inferrer.set(.available)
        let failing = try #require(model.openEditor(entry: nil))
        failing.text = Self.errorText
        let failingSheet = services.moodSheet(for: failing)
        #expect(failingSheet.isSuggesting)
        await failingSheet.suggest()
        #expect(!failingSheet.isSuggesting)
        #expect(failingSheet.result == MoodCheckIn(valence: .neutral))
        #expect(await services.finish(failing) == .saved)
        model.editorClosed(failing)
        await model.moodDoneTask?.value
        #expect(model.moodDoneLine == nil)
        #expect(model.errorMessage == nil)
        #expect(inferrer.texts == [Self.errorText, Self.errorText])

        // No mood model on this iPhone.
        let plainRig = try Rig()
        defer { plainRig.cleanUp() }
        let plain = plainRig.model(inferrer: nil)
        await plain.unlock()
        await plain.syncTask?.value
        let plainDraft = try #require(plain.openEditor(entry: nil))
        plainDraft.text = Self.gymText
        #expect(!plain.editorServices().moodSheet(for: plainDraft).isSuggesting)
        #expect(await plain.editorServices().finish(plainDraft) == .saved)
        #expect(plain.moodDoneTask == nil)
        #expect(plain.offeredMoodEntries.isEmpty)
    }

    // MARK: The Done line

    /// Done returns `.saved` while the model still reads the entry; the line shows once it answers, with the entry as
    /// Done saved it. Nothing is added without a tap.
    @Test(.timeLimit(.minutes(1))) func doneLineNeverBlocksDone() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer)
        await model.unlock()
        await model.syncTask?.value
        let held = inferrer.holdNext()
        let draft = try #require(model.openEditor(entry: nil))
        draft.text = Self.gymText

        #expect(await model.editorServices().finish(draft) == .saved)
        model.editorClosed(draft)
        await held.arrived.wait()
        #expect(model.moodDoneLine == nil)
        let entry = try #require(draft.savedEntry)
        let repository = try #require(model.repository)
        #expect(repository.entries.first { $0.id == entry.id } == entry)
        #expect(model.offeredMoodEntries == [entry.id])
        #expect(inferrer.texts == [Self.gymText])

        held.release.open()
        await model.moodDoneTask?.value
        let line = try #require(model.moodDoneLine)
        #expect(line.text == "Add mood: Happy · Fitness?")
        #expect(line.shown == entry)
        #expect(line.suggestion.checkIn == Self.happy)
        #expect(repository.entries.first { $0.id == entry.id }?.extras == [])
    }

    /// Review focus 5: the line shows at most once per entry per unlock, goes by itself after its time or on "×", and
    /// adds nothing without a tap. Nothing about it goes to UserDefaults.
    @Test func doneLineOncePerEntry() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer)
        model.moodDoneLineTime = .milliseconds(100)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)

        let entry = try await write(Self.gymText, in: model)
        await model.moodDoneTask?.value
        #expect(model.moodDoneLine?.shown.id == entry.id)
        #expect(await eventually { model.moodDoneLine == nil })
        #expect(repository.entries.first { $0.id == entry.id }?.extras == [])

        // Done again on the same entry, edited: the model is not asked again, and no line shows.
        let again = try #require(model.openEditor(entry: repository.entries.first { $0.id == entry.id }))
        again.text += "\nThen a long walk home."
        #expect(await model.editorServices().finish(again) == .saved)
        model.editorClosed(again)
        await model.moodDoneTask?.value
        #expect(inferrer.texts.count == 1)
        #expect(model.moodDoneLine == nil)

        // Another entry is asked once; "×" takes the line away and adds nothing.
        let other = try await write(Self.tiredText, in: model)
        await model.moodDoneTask?.value
        #expect(inferrer.texts.count == 2)
        #expect(model.moodDoneLine?.text == "Add mood: Drained · Work?")
        model.dismissDoneMood()
        #expect(model.moodDoneLine == nil)
        #expect(repository.entries.first { $0.id == other.id }?.extras == [])
        #expect(model.offeredMoodEntries == [entry.id, other.id])

        let stored = rig.defaults.dictionaryRepresentation().values.map { "\($0)" }
        #expect(!stored.contains { $0.contains("Drained") || $0.contains(other.id.uuidString) })
        let standard = UserDefaults.standard.dictionaryRepresentation().values.map { "\($0)" }
        #expect(!standard.contains { $0.contains(other.id.uuidString) || $0.contains(entry.id.uuidString) })
    }

    /// "Add" saves the suggestion over the entry as Done saved it (the mood extra, nothing else) and never writes to
    /// Apple Health, also with "Save moods to Apple Health" on. An entry changed since Done is skipped silently.
    @Test func doneLineAddSavesWithoutHealth() async throws {
        var rig = try Rig()
        defer { rig.cleanUp() }
        rig.config.moodToHealth = true
        let writer = FakeMoodWriter()
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer, moodWriter: writer)
        await model.unlock()
        await model.syncTask?.value
        #expect(model.editorServices().saveMood != nil)
        let repository = try #require(model.repository)

        let entry = try await write(Self.gymText, in: model)
        await model.moodDoneTask?.value
        #expect(model.moodDoneLine != nil)
        await model.addDoneMood()
        #expect(model.moodDoneLine == nil)
        let stored = try #require(repository.entries.first { $0.id == entry.id })
        var expected = try #require(
            MoodBackfill.applying(MoodSuggestion(checkIn: Self.happy, confidence: .high), to: entry))
        expected.updatedAt = stored.updatedAt
        #expect(stored == expected)
        #expect(stored.extras == [Extra(kind: "mood", text: "Happy · Fitness")])

        // Changed after Done (another device's edit, pulled by a sync): Add changes nothing and says nothing.
        let other = try await write(Self.tiredText, in: model)
        await model.moodDoneTask?.value
        #expect(model.moodDoneLine?.shown.id == other.id)
        var edited = other
        edited.body += "\nAnd a late train home."
        let editStored = try await repository.save(edited, original: other)
        await model.addDoneMood()
        #expect(model.moodDoneLine == nil)
        #expect(repository.entries.first { $0.id == other.id } == editStored)
        #expect(model.errorMessage == nil)

        try? await Task.sleep(for: .milliseconds(50))
        #expect(writer.saves.isEmpty)
        #expect(writer.requests == 0)
    }

    /// The line is only for an entry with no mood and enough text, and only after Done: not for a mood from the sheet,
    /// not for an imported mood, not for too little text, and not for the save when the app leaves the foreground.
    @Test func doneLineNotForAnEntryWithAMood() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let services = model.editorServices()

        let checkedIn = try #require(model.openEditor(entry: nil))
        checkedIn.text = Self.gymText
        checkedIn.setMood(Self.calm)
        #expect(await services.finish(checkedIn) == .saved)
        model.editorClosed(checkedIn)

        let written = Date(timeIntervalSince1970: 1_797_516_309)
        let imported = try await repository.save(
            Entry(
                id: UUID(), day: "2026-12-17", timeZone: "UTC", createdAt: written, updatedAt: written,
                title: "Dinner", body: Self.tiredText, extras: [Extra(kind: "mood", text: "Joyful · Family")]),
            original: nil)
        let opened = try #require(model.openEditor(entry: imported))
        opened.text += "\nThen home."
        #expect(await services.finish(opened) == .saved)
        model.editorClosed(opened)

        let short = try #require(model.openEditor(entry: nil))
        short.text = "Gym."
        #expect(await services.finish(short) == .saved)
        model.editorClosed(short)

        let leaving = try #require(model.openEditor(entry: nil))
        leaving.text = Self.gymText
        await model.saveOpenDraft()?.value
        #expect(leaving.savedWhileOpen)
        #expect(await services.discard(leaving) == .discarded)
        model.editorClosed(leaving)

        #expect(model.moodDoneTask == nil)
        #expect(model.moodDoneLine == nil)
        #expect(model.offeredMoodEntries.isEmpty)
        #expect(inferrer.texts.isEmpty)
    }

    /// D2: an answer for an earlier Done never shows once another editor opened, also after that editor closed again,
    /// and never replaces the line of a later Done: opening an editor cancels the question. A line that shows goes when
    /// an editor opens, and Add then changes nothing.
    @Test func doneLineNotOverAnotherEditor() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)

        // Done on A (slow), then "+": editor B opens and is cancelled before A's answer comes.
        let held = inferrer.holdNext()
        _ = try await write(Self.gymText, in: model)
        await held.arrived.wait()
        let first = model.moodDoneTask
        let next = try #require(model.openEditor(entry: nil))
        #expect(inferrer.cancelled == [Self.gymText])
        model.editorClosed(next)
        held.release.open()
        await first?.value
        #expect(model.moodDoneLine == nil)

        // Done on A (slow), then Done on B (fast): B's line stays when A's answer comes.
        let slow = inferrer.holdNext()
        _ = try await write(Self.gymText + " Again.", in: model)
        await slow.arrived.wait()
        let slowTask = model.moodDoneTask
        let other = try await write(Self.tiredText, in: model)
        await model.moodDoneTask?.value
        #expect(model.moodDoneLine?.shown.id == other.id)
        slow.release.open()
        await slowTask?.value
        #expect(model.moodDoneLine?.shown.id == other.id)
        #expect(model.moodDoneLine?.text == "Add mood: Drained · Work?")

        _ = try #require(model.openEditor(entry: repository.entries.first { $0.id == other.id }))
        #expect(model.moodDoneLine == nil)
        await model.addDoneMood()
        #expect(repository.entries.first { $0.id == other.id }?.extras == [])
    }

    /// Only the last Done's question runs: a new one cancels the one before, and the lock cancels the one that runs, so
    /// the model reads nothing more for this unlock.
    @Test func lockCancelsEveryPendingQuestion() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer)
        await model.unlock()
        await model.syncTask?.value
        let services = model.editorServices()
        let first = inferrer.holdNext()
        let second = inferrer.holdNext()
        // Two drafts made before either Done (the app has one editor at a time; a test can make two).
        let a = try #require(model.openEditor(entry: nil))
        a.text = Self.gymText
        let b = try #require(model.openEditor(entry: nil))
        b.text = Self.tiredText

        #expect(await services.finish(a) == .saved)
        await first.arrived.wait()
        let firstTask = model.moodDoneTask
        #expect(inferrer.cancelled.isEmpty)
        #expect(await services.finish(b) == .saved)
        await second.arrived.wait()
        let secondTask = model.moodDoneTask
        #expect(inferrer.cancelled == [Self.gymText])

        model.lockNow()
        #expect(inferrer.cancelled == [Self.gymText, Self.tiredText])
        first.release.open()
        second.release.open()
        await firstTask?.value
        await secondTask?.value
        #expect(model.moodDoneLine == nil)
        #expect(model.offeredMoodEntries.isEmpty)
    }

    /// The line is offered only when the editor stored a change: an opened entry closed with Done and no edit gets no
    /// line. A change stored when the app left the foreground counts: Done then saves nothing new, and the line shows.
    @Test func doneLineOnlyAfterAChange() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        let services = model.editorServices()
        let written = Date(timeIntervalSince1970: 1_797_516_309)
        let stored = try await repository.save(
            Entry(
                id: UUID(), day: "2026-12-17", timeZone: "UTC", createdAt: written, updatedAt: written,
                title: "Run", body: Self.gymText),
            original: nil)

        let unchanged = try #require(model.openEditor(entry: stored))
        #expect(await services.finish(unchanged) == .saved)
        model.editorClosed(unchanged)
        #expect(model.moodDoneTask == nil)
        #expect(model.offeredMoodEntries.isEmpty)
        #expect(inferrer.texts.isEmpty)

        let edited = try #require(model.openEditor(entry: stored))
        edited.text += " Then home."
        #expect(await services.finish(edited) == .saved)
        model.editorClosed(edited)
        await model.moodDoneTask?.value
        #expect(inferrer.texts.count == 1)
        #expect(model.moodDoneLine?.shown.id == stored.id)

        let fresh = try #require(model.openEditor(entry: nil))
        fresh.text = Self.tiredText
        await model.saveOpenDraft()?.value
        #expect(fresh.savedWhileOpen)
        #expect(await services.finish(fresh) == .saved)
        model.editorClosed(fresh)
        await model.moodDoneTask?.value
        #expect(inferrer.texts.count == 2)
        #expect(model.moodDoneLine?.text == "Add mood: Drained · Work?")
    }

    /// The line shows 10 seconds, and 30 while VoiceOver runs.
    @Test func doneLineStaysLongerWithVoiceOver() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let model = rig.model(inferrer: TestInferrer())
        #expect(model.moodDoneLineTime == .seconds(10))
        #expect(model.moodDoneLineVoiceOverTime == .seconds(30))
        model.moodDoneLineTime = .milliseconds(50)
        model.moodDoneLineVoiceOverTime = .milliseconds(600)
        model.isVoiceOverRunning = { true }
        await model.unlock()
        await model.syncTask?.value

        _ = try await write(Self.gymText, in: model)
        await model.moodDoneTask?.value
        #expect(model.moodDoneLine != nil)
        try await Task.sleep(for: .milliseconds(250))
        #expect(model.moodDoneLine != nil)
        #expect(await eventually { model.moodDoneLine == nil })
    }

    // MARK: The lock

    /// The lock clears the offered set and the line; an answer that comes after the lock shows nothing. After the next
    /// unlock the same entry can be offered once more.
    @Test func lockClearsTheOfferedSet() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer)
        await model.unlock()
        await model.syncTask?.value

        let entry = try await write(Self.gymText, in: model)
        await model.moodDoneTask?.value
        #expect(model.moodDoneLine != nil)
        let held = inferrer.holdNext()
        let other = try await write(Self.tiredText, in: model)
        await held.arrived.wait()
        #expect(model.offeredMoodEntries == [entry.id, other.id])
        let task = model.moodDoneTask

        model.lockNow()
        #expect(model.offeredMoodEntries.isEmpty)
        #expect(model.moodDoneLine == nil)
        held.release.open()
        await task?.value
        #expect(model.moodDoneLine == nil)
        #expect(model.offeredMoodEntries.isEmpty)

        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)
        #expect(repository.entries.first { $0.id == other.id }?.extras == [])
        let reopened = try #require(model.openEditor(entry: repository.entries.first { $0.id == entry.id }))
        reopened.text += "\nAnd a swim after it."
        #expect(await model.editorServices().finish(reopened) == .saved)
        model.editorClosed(reopened)
        await model.moodDoneTask?.value
        #expect(inferrer.texts.count == 3)
        #expect(model.offeredMoodEntries == [entry.id])
        #expect(model.moodDoneLine?.shown.id == entry.id)
    }

    // MARK: The stress context

    /// Plan call 8: the live suggestion (the mood sheet and the Done line) gets one context line after the entry's
    /// text, "Context: stress level Elevated.", only when the open editor's "Your day" card has a level for the entry's
    /// day: not before the card read its day, not for a card on another day, not after the editor closed or the lock.
    /// "Suggest moods" never adds it, also while a card with a level is open.
    @Test func moodContextLine() async throws {
        var rig = try Rig()
        defer { rig.cleanUp() }
        rig.config.yourDay = .on
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer, health: DemoHealth())
        await model.unlock()
        await model.syncTask?.value
        let services = model.editorServices()
        let context = "\n\nContext: stress level Elevated."

        // The mood sheet: the card has not read its day yet, then it has a level.
        let first = try #require(model.openEditor(entry: nil))
        first.text = Self.gymText
        let firstCard = try #require(model.makeYourDay(day: first.journalDay))
        await services.moodSheet(for: first).suggest()
        #expect(inferrer.texts.last == Self.gymText)
        await firstCard.load()
        #expect(firstCard.stressLevel == .elevated)
        await services.moodSheet(for: first).suggest()
        #expect(inferrer.texts.last == Self.gymText + context)
        #expect(await services.finish(first) == .saved)
        model.editorClosed(first)
        #expect(firstCard.stressLevel == nil)

        // The Done line.
        let second = try #require(model.openEditor(entry: nil))
        second.text = Self.tiredText
        let secondCard = try #require(model.makeYourDay(day: second.journalDay))
        await secondCard.load()
        #expect(await services.finish(second) == .saved)
        await model.moodDoneTask?.value
        #expect(inferrer.texts.last == Self.tiredText + context)
        #expect(model.moodDoneLine?.text == "Add mood: Drained · Work?")
        model.editorClosed(second)

        // A card on another day than the entry's: no line.
        let third = try #require(model.openEditor(entry: nil))
        third.text = Self.tiredText + " Again."
        let otherDay = try #require(CalendarDay(third.journalDay)?.adding(days: -3).text)
        let otherCard = try #require(model.makeYourDay(day: otherDay))
        await otherCard.load()
        #expect(otherCard.stressLevel == .elevated)
        await services.moodSheet(for: third).suggest()
        #expect(inferrer.texts.last == Self.tiredText + " Again.")

        // "Suggest moods" while a card with a level is open: the entries' texts alone.
        let card = try #require(model.makeYourDay(day: third.journalDay))
        await card.load()
        #expect(card.stressLevel == .elevated)
        let before = inferrer.texts.count
        let run = try #require(model.moodSuggestions)
        run.start()
        await run.runTask?.value
        let batch = Array(inferrer.texts.dropFirst(before))
        #expect(Set(batch) == [Self.gymText, Self.tiredText])
        #expect(!batch.contains { $0.contains("Context:") })

        // The lock clears the card: nothing is left to add.
        model.lockNow()
        #expect(card.stress == nil)
        #expect(card.stressLevel == nil)
    }

    @Test func liveSuggestionCopy() {
        #expect(MoodSuggestionsCopy.suggesting == "Suggesting a mood…")
        #expect(MoodSuggestionsCopy.addMood(Self.happy) == "Add mood: Happy · Fitness?")
        #expect(MoodSuggestionsCopy.addMood(Self.calm) == "Add mood: Calm?")
    }

    // MARK: Helpers

    /// A new entry with `text` through the editor: Done, then the sheet closes. Returns the entry as Done saved it.
    private func write(_ text: String, in model: AppModel) async throws -> Entry {
        let draft = try #require(model.openEditor(entry: nil))
        draft.text = text
        #expect(await model.editorServices().finish(draft) == .saved)
        model.editorClosed(draft)
        return try #require(draft.savedEntry)
    }

    /// Waits until `condition` holds.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(4))
        }
        return condition()
    }

    /// The "Your day" card's photo places: none, and no photo library is read.
    private struct NoPlaces: DayPlaceFinding {
        func places(onDay day: String) async -> [PhotoPlace] { [] }
    }

    /// A set-up app on an in-memory server with fake notifications and marker, no calendars or photo places, no Health
    /// unless given, `inferrer` as its mood model.
    private struct Rig {
        let vault = MemoryVault()
        let api = InMemoryJournalAPI()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoodLiveSuggestionTests-\(UUID().uuidString)", isDirectory: true)
        let defaults: UserDefaults
        var config: AppConfig
        let notifications = FakeNotifications()
        let marker = HabitMarker.temporary()

        init() throws {
            defaults = UserDefaults(suiteName: "MoodLiveSuggestionTests-\(UUID().uuidString)")!
            config = AppConfig(defaults: defaults)
            config.serverURL = URL(string: "https://journal.example.test")
            config.immichURL = URL(string: "https://immich.example.test")
            try vault.storeJournalKey(.generate())
            try vault.store("token", for: .deviceToken)
            try vault.store("immich", for: .immichAPIKey)
        }

        /// `health`: the "Your day" card's Health (none by default); the card never reads photos or calendars here.
        @MainActor func model(
            inferrer: (any MoodInferring)?, moodWriter: (any MoodHealthWriting)? = nil,
            health: (any HealthReading)? = nil
        ) -> AppModel {
            let api = api
            return AppModel(
                vault: vault, config: config, storeDirectory: directory, makeAPI: { _, _ in api },
                makeKeyringServer: { _, _ in api }, biometryLockedOut: { false },
                notificationCenter: NotificationCenter(), notifications: notifications, marker: marker, health: health,
                calendarEvents: nil, dayPlaces: NoPlaces(), moodWriter: moodWriter, transcriber: nil,
                moodInferrer: inferrer, keepAwake: { _ in })
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }
}
