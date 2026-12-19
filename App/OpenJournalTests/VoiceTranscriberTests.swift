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

    @Test func realTranscriberAsksForVolatileAndFinalResults() {
        // Volatile results show grey in the panel while the words come; final results are the phrases.
        #expect(SpeechAnalyzerTranscriber.preset.reportingOptions.contains(.volatileResults))
    }
}
