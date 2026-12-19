import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import OpenJournal

/// A transcriber that a test drives: it records each start, stop and cancel, sends what the test gives it, and at a stop
/// sends `lastEvents` before its stream ends, as the real one sends the phrase that it still finishes from what it
/// heard. A cancel sends `lastEvents` too, as a phrase that the real one finished just before the cancel would come:
/// the panel must drop it.
final class ScriptedTranscriber: VoiceTranscribing {
    private struct State {
        var events: AsyncThrowingStream<VoiceEvent, Error>.Continuation?
        var starts: [Locale] = []
        var stops = 0
        var cancels = 0
        var stopHeld: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())
    private let startError: VoiceError?
    private let lastEvents: [VoiceEvent]
    /// A stop waits for `releaseStop()` before it sends `lastEvents`.
    private let holdsStop: Bool

    init(startError: VoiceError? = nil, lastEvents: [VoiceEvent] = [], holdsStop: Bool = false) {
        self.startError = startError
        self.lastEvents = lastEvents
        self.holdsStop = holdsStop
    }

    var starts: [Locale] { state.withLock { $0.starts } }
    /// The number of `stop()` calls (counted when a stop begins).
    var stops: Int { state.withLock { $0.stops } }
    var cancels: Int { state.withLock { $0.cancels } }
    var isStopHeld: Bool { state.withLock { $0.stopHeld != nil } }

    func start(locale: Locale) async throws -> AsyncThrowingStream<VoiceEvent, Error> {
        state.withLock { $0.starts.append(locale) }
        if let startError { throw startError }
        let (stream, events) = AsyncThrowingStream.makeStream(of: VoiceEvent.self)
        state.withLock { $0.events = events }
        return stream
    }

    func stop() async {
        state.withLock { $0.stops += 1 }
        if holdsStop {
            await withCheckedContinuation { continuation in state.withLock { $0.stopHeld = continuation } }
        }
        let events = state.withLock { state in
            defer { state.events = nil }
            return state.events
        }
        for event in lastEvents { events?.yield(event) }
        events?.finish()
    }

    func cancel() async {
        let events = state.withLock { state in
            state.cancels += 1
            defer { state.events = nil }
            return state.events
        }
        for event in lastEvents { events?.yield(event) }
        events?.finish()
    }

    /// Sends `event` to the run that listens now; nothing after a stop.
    func send(_ event: VoiceEvent) {
        state.withLock { $0.events }?.yield(event)
    }

    /// Ends the run with `error`, as an analyzer error does.
    func fail(_ error: Error) {
        let events = state.withLock { state in
            defer { state.events = nil }
            return state.events
        }
        events?.finish(throwing: error)
    }

    func releaseStop() {
        let held = state.withLock { state in
            defer { state.stopHeld = nil }
            return state.stopHeld
        }
        held?.resume()
    }
}

/// The editor's voice panel: what it shows, what goes into the entry, and when it stops.
@MainActor
struct VoicePanelModelTests {
    /// The phrases the panel handed to the entry, and the permission prompts.
    @MainActor final class Entry {
        var phrases: [String] = []
        let asked = Mutex(0)
    }

    nonisolated static let english = Locale(identifier: "en_US")
    nonisolated static let portuguese = Locale(identifier: "pt_BR")

    private func panel(
        _ transcriber: any VoiceTranscribing, granted: Bool = true,
        languages: VoiceLanguages = .fixed([VoicePanelModelTests.english, VoicePanelModelTests.portuguese]),
        center: NotificationCenter = NotificationCenter()
    ) -> (VoicePanelModel, Entry) {
        let entry = Entry()
        let asked = entry
        let panel = VoicePanelModel(
            transcriber: transcriber, insert: { entry.phrases.append($0) },
            permissions: { [asked] in
                await MainActor.run { asked.asked.withLock { $0 += 1 } }
                return granted
            }, languages: languages, notificationCenter: center)
        return (panel, entry)
    }

    /// The grey text that can still change stays in the panel; a finished phrase goes into the entry and clears it.
    @Test func phrasesGoInAndVolatileTextStaysInThePanel() async throws {
        let transcriber = ScriptedTranscriber()
        let (panel, entry) = panel(transcriber)
        await panel.start(locale: Self.english)
        #expect(panel.state == .listening)
        #expect(panel.isListening)

        transcriber.send(.volatile("Went to"))
        #expect(await eventually { panel.volatileText == "Went to" })
        #expect(entry.phrases.isEmpty)
        transcriber.send(.phrase("Went to the gym"))
        #expect(await eventually { entry.phrases == ["Went to the gym"] })
        #expect(panel.volatileText.isEmpty)
        #expect(panel.state == .listening)
    }

    /// The microphone and speech permissions are asked at the start, never when the panel is made. Denied: the panel
    /// says so and the transcriber never starts; Stop (the note's close) hides it.
    @Test func permissionsAreAskedAtTheStartOnly() async throws {
        let transcriber = ScriptedTranscriber()
        let (panel, entry) = panel(transcriber, granted: false)
        #expect(entry.asked.withLock { $0 } == 0)
        #expect(panel.state == .idle)

        await panel.toggle()
        #expect(entry.asked.withLock { $0 } == 1)
        #expect(panel.state == .denied)
        #expect(!panel.isListening)
        #expect(transcriber.starts.isEmpty)
        await panel.stop()
        #expect(panel.state == .idle)
        #expect(transcriber.stops == 0)
    }

    /// Stop: the panel shows it stopped at once, before the transcriber's stop ends. The phrase that the transcriber
    /// still finishes from what it heard goes in; its grey text does not.
    @Test func stopKeepsTheLastPhrase() async throws {
        let transcriber = ScriptedTranscriber(
            lastEvents: [.volatile("Lunch with"), .phrase("Lunch with Ana")], holdsStop: true)
        let (panel, entry) = panel(transcriber)
        await panel.start(locale: Self.english)
        transcriber.send(.volatile("Lunch"))
        #expect(await eventually { panel.volatileText == "Lunch" })

        let stopping = Task { await panel.stop() }
        #expect(await eventually { transcriber.isStopHeld })
        #expect(panel.state == .idle)
        #expect(panel.volatileText.isEmpty)
        #expect(!panel.isListening)
        #expect(panel.isFinishing)
        transcriber.releaseStop()
        await stopping.value
        #expect(entry.phrases == ["Lunch with Ana"])
        #expect(panel.volatileText.isEmpty)
        #expect(panel.state == .idle)
        #expect(!panel.isFinishing)
        #expect(transcriber.stops == 1)
        #expect(transcriber.cancels == 0)
    }

    /// A second stop while the first one still waits for the transcriber (Stop, then Done) returns only after the last
    /// phrase went in.
    @Test func secondStopWaitsForTheFirst() async throws {
        let transcriber = ScriptedTranscriber(lastEvents: [.phrase("Lunch with Ana")], holdsStop: true)
        let (panel, entry) = panel(transcriber)
        await panel.start(locale: Self.english)
        let first = Task { await panel.stop() }
        #expect(await eventually { transcriber.isStopHeld })

        let second = Task {
            await panel.stop()
            return entry.phrases
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(entry.phrases.isEmpty)
        #expect(panel.isFinishing)
        transcriber.releaseStop()
        // What the entry had when the second stop returned.
        #expect(await second.value == ["Lunch with Ana"])
        await first.value
        #expect(transcriber.stops == 1)
        #expect(!panel.isFinishing)
    }

    /// Close (the lock, the editor's close) cancels the transcriber (no finalize) and drops a phrase that still comes.
    @Test func closeCancelsAndDropsTheLastPhrase() async throws {
        let transcriber = ScriptedTranscriber(lastEvents: [.phrase("Lunch with Ana")])
        let (panel, entry) = panel(transcriber)
        await panel.start(locale: Self.english)
        panel.close()
        #expect(panel.state == .idle)
        #expect(await eventually { transcriber.cancels == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(transcriber.stops == 0)
        #expect(entry.phrases.isEmpty)
    }

    /// The language's speech model downloads first: "Downloading the speech model…" with its progress, then
    /// listening.
    @Test func downloadShowsProgress() async throws {
        let transcriber = ScriptedTranscriber()
        let (panel, _) = panel(transcriber)
        await panel.start(locale: Self.english)
        transcriber.send(.downloading(0.25))
        #expect(await eventually { panel.state == .downloading(0.25) })
        #expect(panel.isListening)
        transcriber.send(.downloading(1))
        #expect(await eventually { panel.state == .listening })
    }

    /// A start that fails, and a run that ends with an error, show the failure; Stop hides it.
    @Test func failureShowsTheNote() async throws {
        let broken = ScriptedTranscriber(startError: .unsupportedLanguage)
        let (panel, _) = panel(broken)
        await panel.start(locale: Self.english)
        #expect(panel.state == .failed)
        await panel.stop()
        #expect(panel.state == .idle)

        let transcriber = ScriptedTranscriber()
        let (running, entry) = self.panel(transcriber)
        await running.start(locale: Self.english)
        transcriber.send(.phrase("Gym"))
        transcriber.fail(VoiceError.noMicrophone)
        #expect(await eventually { running.state == .failed })
        #expect(entry.phrases == ["Gym"])
    }

    /// The language menu comes from its source; the first start uses the preferred language. Another language stops
    /// and starts again in it.
    @Test func languagesComeFromTheirSource() async throws {
        let transcriber = ScriptedTranscriber()
        let languages = VoiceLanguages(
            supported: { [Self.english] }, preferred: { Self.portuguese })
        let (panel, _) = panel(transcriber, languages: languages)
        await panel.toggle()
        #expect(panel.state == .listening)
        #expect(panel.language == Self.portuguese)
        // The preferred language is in the menu even when the source did not list it.
        #expect(panel.languages.map(\.identifier).sorted() == ["en_US", "pt_BR"])
        #expect(transcriber.starts == [Self.portuguese])

        await panel.choose(Self.english)
        #expect(transcriber.stops == 1)
        #expect(transcriber.starts == [Self.portuguese, Self.english])
        #expect(panel.language == Self.english)
        #expect(panel.state == .listening)

        // The microphone button stops.
        await panel.toggle()
        #expect(transcriber.stops == 2)
        #expect(panel.state == .idle)
    }

    /// An audio interruption (a call) stops listening; its end does not start it again.
    @Test func interruptionStopsListening() async throws {
        let center = NotificationCenter()
        let transcriber = ScriptedTranscriber()
        let (panel, _) = panel(transcriber, center: center)
        await panel.start(locale: Self.english)

        func post(_ type: AVAudioSession.InterruptionType) {
            center.post(
                name: AVAudioSession.interruptionNotification, object: nil,
                userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
        }
        post(.ended)
        #expect(panel.state == .listening)
        post(.began)
        #expect(await eventually { transcriber.stops == 1 })
        #expect(panel.state == .idle)
        post(.ended)
        #expect(panel.state == .idle)
        #expect(transcriber.starts.count == 1)
    }

    /// No audio file: a panel run (start, grey text, phrases, stop) leaves the app's temporary, Caches and
    /// Application Support folders without a new or changed file. Other suites write files there while this runs, so
    /// the run is tried up to 8 times and passes on the first one with nothing new; a panel that writes a file makes
    /// one on every run.
    @Test func noAudioFile() async throws {
        var found: [String] = []
        for attempt in 0..<8 {
            let before = Self.files()
            let transcriber = FakeTranscriber(phrases: ["Went to the gym", "Lunch with Ana"], pause: .milliseconds(1))
            let (panel, entry) = panel(transcriber)
            await panel.start(locale: Self.english)
            #expect(await eventually { entry.phrases.count == 2 })
            await panel.stop()
            #expect(entry.phrases == ["Went to the gym", "Lunch with Ana"])
            let after = Self.files()
            found = after.filter { before[$0.key] != $0.value }.keys.sorted()
            if found.isEmpty { return }
            try await Task.sleep(for: .milliseconds(100 * (attempt + 1)))
        }
        Issue.record("New or changed files after every panel run: \(found)")
    }

    /// Every file in the app's temporary, Caches and Application Support folders, with its change date and size.
    private static func files() -> [String: String] {
        let manager = FileManager.default
        let roots = [
            manager.temporaryDirectory,
            manager.urls(for: .cachesDirectory, in: .userDomainMask)[0],
            manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
        ]
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        var files: [String: String] = [:]
        for root in roots {
            guard let walk = manager.enumerator(at: root, includingPropertiesForKeys: keys) else { continue }
            for case let url as URL in walk {
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else {
                    continue
                }
                let date = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
                files[url.path] = "\(date) \(values.fileSize ?? 0)"
            }
        }
        return files
    }
}
