import AVFoundation
import Foundation
import Observation

/// Where the voice panel's language menu comes from: its languages, and the one to start with.
struct VoiceLanguages: Sendable {
    var supported: @Sendable () async -> [Locale]
    var preferred: @Sendable () async -> Locale

    /// `SpeechAnalyzerTranscriber`'s: the installed languages plus the iPhone's language, which comes first (else
    /// English (US)).
    static let speech = VoiceLanguages(
        supported: { await SpeechAnalyzerTranscriber.supportedLocales() },
        preferred: { await SpeechAnalyzerTranscriber.defaultLocale() })

    /// A fixed list; the first one comes first (UI tests, with the fake transcriber).
    static func fixed(_ locales: [Locale]) -> VoiceLanguages {
        VoiceLanguages(supported: { locales }, preferred: { locales.first ?? Locale(identifier: "en_US") })
    }
}

/// The editor's voice panel (`VoicePanel`). It asks for the microphone and speech recognition at a start (the system
/// asks only the first time, never before the first tap on the microphone button), listens through the app's one
/// transcriber, shows what it hears now in grey (`volatileText`, never in the entry), and hands each finished phrase
/// to `insert` (the rich text controller puts it at the cursor).
///
/// Two stops:
/// - `stop()` (Stop, the microphone button, another language, an audio interruption, the app leaving the
///   foreground, Done): the panel shows it stopped at once, before it waits for the transcriber's stop. The phrase
///   that the transcriber still finishes from what it heard before the stop goes in; its grey text does not. While
///   that runs `isFinishing` is true (Done waits), and a second `stop()` waits for it too.
/// - `close()` (the lock, the iPhone's lock, the editor's close): the panel stops at once and nothing more goes in,
///   not even that phrase. It never waits: the transcriber's cancel (the microphone off first, nothing finalized)
///   runs in a task of its own. A closed panel never starts again.
///
/// Nothing heard is logged or written to a file.
@MainActor @Observable
final class VoicePanelModel {
    enum State: Equatable {
        case idle
        /// The permission prompt (the first time only) and the start.
        case asking
        case listening
        /// The language's speech model downloads first: the done fraction, 0 … 1.
        case downloading(Double)
        /// The microphone or speech recognition is not allowed.
        case denied
        /// Listening could not start, or it ended with an error.
        case failed
    }

    private(set) var state: State = .idle
    /// What the transcriber hears now, before the phrase is finished: shown grey in the panel only.
    private(set) var volatileText = ""
    /// The language menu (`loadLanguages()`), and the language in use.
    private(set) var languages: [Locale] = []
    private(set) var language: Locale?
    /// Closed by the lock or the editor's close: it never starts again.
    private(set) var isClosed = false
    /// A stop still waits for the transcriber and its last phrase: Done is not allowed yet.
    private(set) var isFinishing = false

    /// One listening run, and what its events still do.
    @MainActor private final class Run {
        enum Phase {
            /// Every event counts.
            case live
            /// Stopped by `stop()`: only finished phrases still go in, until the stream ends.
            case finishing
            /// Closed: nothing more.
            case dropped
        }

        var phase = Phase.live
        var task: Task<Void, Never>?
    }

    @ObservationIgnored private let transcriber: any VoiceTranscribing
    @ObservationIgnored private let insert: @MainActor (String) -> Void
    @ObservationIgnored private let permissions: @Sendable () async -> Bool
    @ObservationIgnored private let source: VoiceLanguages
    /// Runs whose stream has not ended yet.
    @ObservationIgnored private var runs: [Run] = []
    /// The stops that still wait for the transcriber and their last phrases (`isFinishing`), as one task.
    @ObservationIgnored private var finishing: Task<Void, Never>?
    @ObservationIgnored private var finishCount = 0
    @ObservationIgnored private var interruptions: InterruptionObserver?
    /// The longest a stop waits for the last phrases once the transcriber stopped.
    private static let drainLimit = Duration.seconds(1)

    init(
        transcriber: any VoiceTranscribing, insert: @escaping @MainActor (String) -> Void,
        permissions: @escaping @Sendable () async -> Bool = { await VoicePermissions.request() },
        languages: VoiceLanguages = .speech, notificationCenter: NotificationCenter = .default
    ) {
        self.transcriber = transcriber
        self.insert = insert
        self.permissions = permissions
        source = languages
        interruptions = InterruptionObserver(center: notificationCenter) { [weak self] in self?.interrupted() }
    }

    /// Asking, listening or downloading: the microphone button shows it, and a tap stops.
    var isListening: Bool {
        switch state {
        case .asking, .listening, .downloading: true
        case .idle, .denied, .failed: false
        }
    }

    /// The microphone button: a stop while listening; else the languages (once), then a start in the chosen one.
    func toggle() async {
        if isListening {
            await stop()
            return
        }
        if language == nil { await loadLanguages() }
        await start(locale: language ?? Locale(identifier: "en_US"))
    }

    /// The menu's languages from their source, with the preferred one in it; the preferred one is used until the user
    /// picks another.
    func loadLanguages() async {
        let preferred = await source.preferred()
        var list = await source.supported()
        if !list.contains(where: { Self.same($0, preferred) }) { list.insert(preferred, at: 0) }
        languages = list
        if language == nil { language = preferred }
    }

    /// Asks for the permissions (the system asks only the first time), then listens in `locale`. A stop or close that
    /// comes while this waits wins.
    func start(locale: Locale) async {
        guard !isListening, !isClosed else { return }
        let run = Run()
        runs.append(run)
        language = locale
        volatileText = ""
        state = .asking
        let granted = await permissions()
        guard run.phase == .live else { return ended(run) }
        guard granted else {
            state = .denied
            return ended(run)
        }
        let stream: AsyncThrowingStream<VoiceEvent, Error>
        do {
            stream = try await transcriber.start(locale: locale)
        } catch {
            if run.phase == .live { state = .failed }
            return ended(run)
        }
        // Closed while it started: the stream is dropped, which ends the transcriber's run too.
        guard run.phase != .dropped else { return ended(run) }
        if run.phase == .live { state = .listening }
        run.task = Task { await self.listen(to: stream, run: run) }
    }

    /// Stop: see the type's notes. It also hides the note of a denied or failed start. It returns once the
    /// transcriber stopped and its last phrase went in.
    func stop() async {
        stopWithoutWaiting(keepingNotes: false)
        await waitForStop()
    }

    /// `stop()` for a caller that cannot wait (an interruption, the app leaving the foreground), while listening only
    /// (a note stays): the panel shows it stopped now; the transcriber's stop and the last phrase follow in a task
    /// (`waitForStop()`).
    func stopWithoutWaiting() {
        stopWithoutWaiting(keepingNotes: true)
    }

    /// Returns once every stop so far has its last phrase in (at once when none runs).
    func waitForStop() async {
        await finishing?.value
    }

    private func stopWithoutWaiting(keepingNotes: Bool) {
        if keepingNotes, !isListening { return }
        let live = markStopped()
        guard !live.isEmpty else { return }
        // One task for every running stop: this one, and any before it.
        let earlier = finishing
        finishCount += 1
        let number = finishCount
        isFinishing = true
        finishing = Task {
            await self.finish(live)
            await earlier?.value
            guard self.finishCount == number else { return }
            self.finishing = nil
            self.isFinishing = false
        }
    }

    /// The live runs now finish, and the panel shows it stopped.
    private func markStopped() -> [Run] {
        let live = runs.filter { $0.phase == .live }
        for run in live { run.phase = .finishing }
        state = .idle
        volatileText = ""
        return live
    }

    /// The transcriber's stop, then the last phrases of `live`.
    private func finish(_ live: [Run]) async {
        await transcriber.stop()
        for run in live {
            guard let task = run.task else { continue }
            let drained = await TimeLimit.finishes(within: Self.drainLimit) {
                await task.value
                return true
            }
            if !drained {
                run.phase = .dropped
                task.cancel()
            }
        }
    }

    /// The lock and the editor's close: see the type's notes. It never waits.
    func close() {
        isClosed = true
        let active = !runs.isEmpty
        for run in runs {
            run.phase = .dropped
            run.task?.cancel()
        }
        runs = []
        state = .idle
        volatileText = ""
        guard active else { return }
        let transcriber = transcriber
        Task { await transcriber.cancel() }
    }

    /// Another language: a run stops (its last phrase still goes in) and starts again in it.
    func choose(_ locale: Locale) async {
        if let language, Self.same(language, locale) { return }
        language = locale
        guard isListening else { return }
        await stop()
        await start(locale: locale)
    }

    // MARK: Events

    private func listen(to stream: AsyncThrowingStream<VoiceEvent, Error>, run: Run) async {
        do {
            for try await event in stream {
                guard run.phase != .dropped else { break }
                if run.phase == .live {
                    handle(event)
                } else if case .phrase(let text) = event {
                    insert(text)
                }
            }
            // The transcriber ended without a stop: the panel closes.
            if run.phase == .live { state = .idle }
        } catch {
            if run.phase == .live { state = .failed }
        }
        if run.phase == .live { volatileText = "" }
        ended(run)
    }

    private func handle(_ event: VoiceEvent) {
        switch event {
        case .volatile(let text):
            volatileText = text
            if state != .listening { state = .listening }
        case .phrase(let text):
            volatileText = ""
            if state != .listening { state = .listening }
            insert(text)
        case .downloading(let done):
            state = done >= 1 ? .listening : .downloading(done)
        }
    }

    private func ended(_ run: Run) {
        runs.removeAll { $0 === run }
    }

    /// A call or another app took the audio: stop, as Stop does.
    private func interrupted() {
        stopWithoutWaiting()
    }

    static func same(_ one: Locale, _ other: Locale) -> Bool {
        one.identifier(.bcp47) == other.identifier(.bcp47)
    }
}

/// Calls `action` on the main actor when an audio interruption begins; removed when this object goes away.
private final class InterruptionObserver {
    private let center: NotificationCenter
    private let token: NSObjectProtocol

    init(center: NotificationCenter, action: @escaping @MainActor @Sendable () -> Void) {
        self.center = center
        token = center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
            note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard type == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { action() }
        }
    }

    deinit { center.removeObserver(token) }
}
