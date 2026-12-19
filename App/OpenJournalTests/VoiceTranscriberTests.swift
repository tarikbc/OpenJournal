import Foundation
import Speech
import Synchronization
import Testing
@testable import OpenJournal

/// The voice panel's transcribers: the Debug fake that UI tests script with "-uitest-voice", and how the real one asks
/// for results. The real one needs the microphone, so no test starts it.
struct VoiceTranscriberTests {
    /// What a listener got from a stream, read from any task.
    private final class Heard: Sendable {
        private let state = Mutex<(events: [VoiceEvent], ended: Bool)>(([], false))
        var events: [VoiceEvent] { state.withLock { $0.events } }
        var ended: Bool { state.withLock { $0.ended } }
        func append(_ event: VoiceEvent) { state.withLock { $0.events.append(event) } }
        func end() { state.withLock { $0.ended = true } }

        /// Reads `stream` to its end in a new task.
        func listen(to stream: AsyncThrowingStream<VoiceEvent, Error>) -> Task<Void, Error> {
            Task {
                for try await event in stream { append(event) }
                end()
            }
        }
    }

    /// A wait that goes on only when the test opens it.
    private final class Gate: Sendable {
        private let state = Mutex<(open: Bool, waiting: CheckedContinuation<Void, Never>?)>((false, nil))
        var isWaiting: Bool { state.withLock { $0.waiting != nil } }

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let goOn = state.withLock { state in
                    if state.open { return true }
                    state.waiting = continuation
                    return false
                }
                if goOn { continuation.resume() }
            }
        }

        func open() {
            let waiting = state.withLock { state in
                state.open = true
                defer { state.waiting = nil }
                return state.waiting
            }
            waiting?.resume()
        }
    }

    private final class Counter: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }
        func increment() { count.withLock { $0 += 1 } }
    }

    /// Ends a run in the tests before the model, the analyzer and the microphone.
    private struct SetUpStopped: Error {}

    /// Real transcriber steps that never reach the system: the locale step waits for `gate`, and each run that
    /// would set up the model, the analyzer and the microphone is counted and stopped there.
    private static func steps(gate: Gate? = nil, setUps: Counter) -> SpeechSteps {
        SpeechSteps(
            isAvailable: { true },
            resolveLocale: { locale in
                await gate?.wait()
                return locale
            },
            beforeSetUp: {
                setUps.increment()
                throw SetUpStopped()
            })
    }

    /// Reads `stream` to its end: the events, and the error it ended with.
    private func drain(_ stream: AsyncThrowingStream<VoiceEvent, Error>) async -> ([VoiceEvent], Error?) {
        var events: [VoiceEvent] = []
        do {
            for try await event in stream { events.append(event) }
            return (events, nil)
        } catch {
            return (events, error)
        }
    }

    /// Polls `condition` until it holds, for up to five seconds.
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<1000 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @Test func fakeTranscriberScript() async throws {
        let fake = FakeTranscriber(phrases: ["Went to the gym", "Lunch with Ana"], pause: .milliseconds(5))
        let heard = Heard()
        let listening = heard.listen(to: try await fake.start(locale: Locale(identifier: "en_US")))

        #expect(await eventually { heard.events.count == 4 })
        // For each phrase one volatile text, then the finished phrase.
        #expect(
            heard.events == [
                .volatile("Went to the gym"), .phrase("Went to the gym"),
                .volatile("Lunch with Ana"), .phrase("Lunch with Ana"),
            ])
        // The script is over, but the fake still listens until stop().
        try await Task.sleep(for: .milliseconds(100))
        #expect(!heard.ended)

        await fake.stop()
        try await listening.value
        #expect(heard.ended)
        #expect(heard.events.count == 4)
    }

    @Test func fakeStopEndsTheStreamAtOnce() async throws {
        // A long pause: nothing is heard before the stop, and nothing after it.
        let fake = FakeTranscriber(phrases: ["Went to the gym"], pause: .seconds(30))
        let heard = Heard()
        let listening = heard.listen(to: try await fake.start(locale: Locale(identifier: "en_US")))

        await fake.stop()
        try await listening.value
        #expect(heard.ended)
        #expect(heard.events.isEmpty)
    }

    @Test func fakeScriptFromLaunchArguments() {
        #expect(
            FakeTranscriber.script(from: ["app", "-uitest-memory", "-uitest-voice", "Went to the gym|Lunch with Ana"])
                == ["Went to the gym", "Lunch with Ana"])
        // Without the argument the real transcriber is used.
        #expect(FakeTranscriber.script(from: ["app", "-uitest-memory"]) == nil)
        // The argument without phrases: the fake listens and hears nothing.
        #expect(FakeTranscriber.script(from: ["app", "-uitest-voice"]) == [])
        #expect(FakeTranscriber.script(from: ["app", "-uitest-voice", "-uitest-memory"]) == [])
        // Spaces around a phrase and empty phrases are dropped.
        #expect(FakeTranscriber.script(from: ["app", "-uitest-voice", " One | |Two "]) == ["One", "Two"])
    }

    @Test func stopDuringStartWins() async throws {
        // A lock while start still waits (here for the language): the stop wins.
        let gate = Gate()
        let setUps = Counter()
        let transcriber = SpeechAnalyzerTranscriber(steps: Self.steps(gate: gate, setUps: setUps))
        let starting = Task { try await transcriber.start(locale: Locale(identifier: "en_US")) }
        #expect(await eventually { gate.isWaiting })

        await transcriber.stop()
        gate.open()
        let (events, failure) = await drain(try await starting.value)

        // The stream is already finished, with nothing in it, and no run went on to the microphone.
        #expect(events.isEmpty)
        #expect(failure == nil)
        #expect(setUps.value == 0)
    }

    @Test func cancelDuringStartWins() async throws {
        // The lock cancels while start still waits: the cancel wins as a stop does, and no run goes to the microphone.
        let gate = Gate()
        let setUps = Counter()
        let transcriber = SpeechAnalyzerTranscriber(steps: Self.steps(gate: gate, setUps: setUps))
        let starting = Task { try await transcriber.start(locale: Locale(identifier: "en_US")) }
        #expect(await eventually { gate.isWaiting })

        await transcriber.cancel()
        gate.open()
        let (events, failure) = await drain(try await starting.value)
        #expect(events.isEmpty)
        #expect(failure == nil)
        #expect(setUps.value == 0)
    }

    @Test func fakeCancelEndsTheStreamAtOnce() async throws {
        let fake = FakeTranscriber(phrases: ["Went to the gym"], pause: .seconds(30))
        let heard = Heard()
        let listening = heard.listen(to: try await fake.start(locale: Locale(identifier: "en_US")))

        await fake.cancel()
        try await listening.value
        #expect(heard.ended)
        #expect(heard.events.isEmpty)
    }

    /// Where `SpeechTranscriber` does not run, the app has no transcriber: no microphone button and no permission
    /// prompt. Making one asks nothing and starts nothing.
    @Test func noTranscriberWhereSpeechTranscriberIsNotAvailable() {
        let setUps = Counter()
        var steps = Self.steps(setUps: setUps)
        steps.isAvailable = { false }
        #expect(SpeechAnalyzerTranscriber.available(steps: steps) == nil)
        steps.isAvailable = { true }
        #expect(SpeechAnalyzerTranscriber.available(steps: steps) != nil)
        #expect(setUps.value == 0)
    }

    @Test func startAfterStopStillListens() async throws {
        // A stop before a start does not block it: the run goes on to its setup.
        let setUps = Counter()
        let transcriber = SpeechAnalyzerTranscriber(steps: Self.steps(setUps: setUps))
        await transcriber.stop()

        let (events, failure) = await drain(try await transcriber.start(locale: Locale(identifier: "en_US")))
        #expect(events.isEmpty)
        #expect(failure is SetUpStopped)
        #expect(setUps.value == 1)
    }

    @Test func stopTimeLimitGivesUp() async {
        // A finalize that never ends: the stop gives up after its time limit (then it cancels the analyzer).
        let gate = Gate()
        let clock = ContinuousClock()
        let began = clock.now
        let inTime = await TimeLimit.finishes(within: .milliseconds(50)) {
            await gate.wait()
            return true
        }
        #expect(!inTime)
        #expect(clock.now - began < .seconds(2))
        gate.open()

        // Work that ends in time gives its own answer.
        #expect(await TimeLimit.finishes(within: .seconds(5)) { true })
        #expect(await TimeLimit.finishes(within: .seconds(5)) { false } == false)
    }

    @Test func quickSuccessIsNeverATimeout() async {
        // The work ends long before the limit: the answer is always its own, never the timer's false. The race was
        // rare (1 in 20 000 runs before the fix), so the loop is long; it takes about 0.1 s.
        for _ in 0..<20_000 {
            #expect(await TimeLimit.finishes(within: .seconds(5)) { true })
        }
    }

    @Test func languageMenuIsInstalledPlusIPhone() {
        let english = Locale(identifier: "en-US")
        let portuguese = Locale(identifier: "pt-BR")
        let german = Locale(identifier: "de-DE")
        // The installed languages, then the iPhone's language when it is not installed yet (it downloads on first use).
        #expect(
            SpeechAnalyzerTranscriber.menuLanguages(installed: [english], iPhone: german).map(\.identifier)
                == ["en-US", "de-DE"])
        // Not twice, also when the two names are written differently.
        let samePortuguese = Locale(identifier: "pt_BR")
        #expect(
            SpeechAnalyzerTranscriber.menuLanguages(installed: [english, portuguese], iPhone: samePortuguese)
                .map(\.identifier) == ["en-US", "pt-BR"])
        // The iPhone's language is not supported: the installed ones only.
        #expect(
            SpeechAnalyzerTranscriber.menuLanguages(installed: [english], iPhone: nil).map(\.identifier) == ["en-US"])
    }

    @Test func realTranscriberAsksForVolatileAndFinalResults() {
        // Volatile results show grey in the panel while the words come; final results are the phrases.
        #expect(SpeechAnalyzerTranscriber.preset.reportingOptions.contains(.volatileResults))
    }
}
