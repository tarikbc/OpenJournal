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
    /// Calm (low). It records every text it reads, and can hold the next call until it is released.
    private final class TestInferrer: MoodInferring {
        private struct ModelError: Error {}

        private struct State {
            var availability: MoodInferenceAvailability
            var texts: [String] = []
            var hold: (arrived: TestGate, release: TestGate)?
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

        /// The next call opens `arrived`, then waits for `release`.
        func holdNext() -> (arrived: TestGate, release: TestGate) {
            let hold = (arrived: TestGate(), release: TestGate())
            state.withLock { $0.hold = hold }
            return hold
        }

        func availability() -> MoodInferenceAvailability {
            state.withLock { $0.availability }
        }

        func suggest(for text: String) async throws -> MoodSuggestion {
            let hold = state.withLock { state -> (arrived: TestGate, release: TestGate)? in
                state.texts.append(text)
                defer { state.hold = nil }
                return state.hold
            }
            if let hold {
                hold.arrived.open()
                await hold.release.wait()
            }
            if text.contains("error") { throw ModelError() }
            if text.contains("gym") { return MoodSuggestion(checkIn: MoodLiveSuggestionTests.happy, confidence: .high) }
            if text.contains("tired") {
                return MoodSuggestion(checkIn: MoodLiveSuggestionTests.drained, confidence: .medium)
            }
            return MoodSuggestion(checkIn: MoodLiveSuggestionTests.calm, confidence: .low)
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
        #expect(model.offeredMoodEntries.isEmpty)
        #expect(inferrer.texts.count == 1)

        // The entry has a mood now: the sheet opens on it and asks nothing.
        let again = services.moodSheet(for: draft)
        #expect(again.hasMood)
        #expect(!again.isSuggesting)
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

    /// An answer that comes after the user opened another editor shows nothing, and a line that shows goes when an
    /// editor opens: Add then changes nothing.
    @Test func doneLineNotOverAnotherEditor() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let inferrer = TestInferrer()
        let model = rig.model(inferrer: inferrer)
        await model.unlock()
        await model.syncTask?.value
        let repository = try #require(model.repository)

        let held = inferrer.holdNext()
        _ = try await write(Self.gymText, in: model)
        await held.arrived.wait()
        let next = try #require(model.openEditor(entry: nil))
        held.release.open()
        await model.moodDoneTask?.value
        #expect(model.moodDoneLine == nil)
        model.editorClosed(next)

        let other = try await write(Self.tiredText, in: model)
        await model.moodDoneTask?.value
        #expect(model.moodDoneLine != nil)
        _ = try #require(model.openEditor(entry: repository.entries.first { $0.id == other.id }))
        #expect(model.moodDoneLine == nil)
        await model.addDoneMood()
        #expect(repository.entries.first { $0.id == other.id }?.extras == [])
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

    /// A set-up app on an in-memory server with fake notifications and marker, no Health or calendars, `inferrer` as
    /// its mood model.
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

        @MainActor func model(inferrer: (any MoodInferring)?, moodWriter: (any MoodHealthWriting)? = nil) -> AppModel {
            let api = api
            return AppModel(
                vault: vault, config: config, storeDirectory: directory, makeAPI: { _, _ in api },
                makeKeyringServer: { _, _ in api }, biometryLockedOut: { false },
                notificationCenter: NotificationCenter(), notifications: notifications, marker: marker, health: nil,
                calendarEvents: nil, dayPlaces: nil, moodWriter: moodWriter, transcriber: nil, moodInferrer: inferrer,
                keepAwake: { _ in })
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }
}
