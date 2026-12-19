#if DEBUG
import Foundation
import Synchronization

/// A transcriber for UI tests: no microphone, no speech model and no permission prompt. When started it plays a
/// script: for each phrase one volatile text, then the finished phrase, with a short pause before each. Then it
/// listens (hears nothing) until `stop()` or `cancel()`, which end the stream at once; nothing comes after them.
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

    /// As the real one, a stop that comes while this runs wins: the stream is then already finished.
    func start(locale: Locale) async throws -> AsyncThrowingStream<VoiceEvent, Error> {
        let ticket = listening.stops
        let (stream, events) = AsyncThrowingStream.makeStream(of: VoiceEvent.self)
        let started = listening.begin(ticket: ticket, events: events) { [phrases, pause] in
            let script = Task {
                for phrase in phrases {
                    try await Task.sleep(for: pause)
                    events.yield(.volatile(phrase))
                    try await Task.sleep(for: pause)
                    events.yield(.phrase(phrase))
                }
            }
            events.onTermination = { _ in script.cancel() }
            return script
        }
        if !started { events.finish() }
        return stream
    }

    func stop() async {
        listening.end()
    }

    /// As `stop()`: the fake has nothing to finalize.
    func cancel() async {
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

    private let state = Mutex<(run: Run?, stops: Int)>((nil, 0))

    /// The number of `end()` calls (stops).
    var stops: Int { state.withLock { $0.stops } }

    /// Starts the script and makes it the current run, unless a stop came since `ticket` (then false, and no script).
    /// A new run ends the one before it.
    func begin(
        ticket: Int, events: AsyncThrowingStream<VoiceEvent, Error>.Continuation,
        script: @Sendable () -> Task<Void, Error>
    ) -> Bool {
        let (started, previous) = state.withLock { state -> (Bool, Run?) in
            guard state.stops == ticket else { return (false, nil) }
            let previous = state.run
            state.run = Run(events: events, script: script())
            return (true, previous)
        }
        previous?.end()
        return started
    }

    func end() {
        let current = state.withLock { state in
            state.stops += 1
            defer { state.run = nil }
            return state.run
        }
        current?.end()
    }
}
#endif
