#if DEBUG
import Foundation
import Synchronization

/// A transcriber for UI tests: no microphone, no speech model and no permission prompt. When started it plays a
/// script: for each phrase one volatile text, then the finished phrase, with a short pause before each. Then it
/// listens (hears nothing) until `stop()`, which ends the stream at once; nothing comes after the stop.
///
/// The launch argument "-uitest-voice" with the phrases in the next argument, separated by "|" (for example
/// "-uitest-voice", "Went to the gym|Lunch with Ana"), selects it.
struct FakeTranscriber: VoiceTranscribing {
    static let launchArgument = "-uitest-voice"

    let phrases: [String]
    let pause: Duration
    private let listening = FakeListening()

    init(phrases: [String], pause: Duration = .milliseconds(400)) {
        self.phrases = phrases
        self.pause = pause
    }

    /// The phrases after "-uitest-voice": nil without the argument; [] when no phrases follow it.
    static func script(from arguments: [String]) -> [String]? {
        guard let index = arguments.firstIndex(of: launchArgument) else { return nil }
        let next = index + 1
        guard next < arguments.count, !arguments[next].hasPrefix("-") else { return [] }
        return arguments[next].split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    func start(locale: Locale) async throws -> AsyncThrowingStream<VoiceEvent, Error> {
        let (stream, events) = AsyncThrowingStream.makeStream(of: VoiceEvent.self)
        let script = Task { [phrases, pause] in
            for phrase in phrases {
                try await Task.sleep(for: pause)
                events.yield(.volatile(phrase))
                try await Task.sleep(for: pause)
                events.yield(.phrase(phrase))
            }
        }
        events.onTermination = { _ in script.cancel() }
        listening.begin(events: events, script: script)
        return stream
    }

    func stop() async {
        listening.end()
    }
}

/// The fake's current run, shared by the copies of a fake.
private final class FakeListening: Sendable {
    private struct Run {
        let events: AsyncThrowingStream<VoiceEvent, Error>.Continuation
        let script: Task<Void, Error>

        func end() {
            script.cancel()
            events.finish()
        }
    }

    private let run = Mutex<Run?>(nil)

    /// A new run ends the one before it.
    func begin(events: AsyncThrowingStream<VoiceEvent, Error>.Continuation, script: Task<Void, Error>) {
        let previous = run.withLock { run in
            defer { run = Run(events: events, script: script) }
            return run
        }
        previous?.end()
    }

    func end() {
        let current = run.withLock { run in
            defer { run = nil }
            return run
        }
        current?.end()
    }
}
#endif
