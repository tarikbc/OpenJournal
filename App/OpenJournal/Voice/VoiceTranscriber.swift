import AVFoundation
import Foundation
import Speech
import Synchronization

/// What the voice panel hears while it listens.
enum VoiceEvent: Sendable, Equatable {
    /// Text that can still change. The panel shows it grey; it never goes into the entry.
    case volatile(String)
    /// A finished phrase. The panel puts it into the entry (`VoiceText.insertion`).
    case phrase(String)
    /// The speech model for the language downloads first: the done fraction, 0 … 1.
    case downloading(Double)
}

/// Speech to text. `start` listens and returns what it hears; `stop` ends listening, and the stream ends after the
/// last finished phrase (a stop waits for it a few seconds at most); `cancel` ends listening and drops what was not
/// finished (the lock), and the stream ends at once. A new `start` ends the run before it. A stop or a cancel always
/// wins: one that comes while `start` still runs makes `start` return a stream that is already finished, and the
/// microphone never turns on.
protocol VoiceTranscribing: Sendable {
    func start(locale: Locale) async throws -> AsyncThrowingStream<VoiceEvent, Error>
    func stop() async
    func cancel() async
}

enum VoiceError: Error, Equatable {
    /// `SpeechTranscriber` does not run on this iPhone.
    case unavailable
    /// `SpeechTranscriber` has no model for the language.
    case unsupportedLanguage
    /// No microphone input, or its audio cannot go to the speech model.
    case noMicrophone
}

/// Speech to text on this iPhone with `SpeechAnalyzer` and `SpeechTranscriber`. The microphone's audio goes from an
/// `AVAudioEngine` tap to the analyzer in memory only: no audio file is written, and nothing heard is logged. The one
/// network use is the speech model's download (`AssetInventory`), which sends no audio.
struct SpeechAnalyzerTranscriber: VoiceTranscribing {
    /// Volatile results while the words come, then one final result for each phrase.
    static let preset = SpeechTranscriber.Preset.progressiveTranscription

    private let listening: SpeechListening

    /// `steps` are the system's; a test can hold or replace them.
    init(steps: SpeechSteps = .system) {
        listening = SpeechListening(steps: steps)
    }

    /// The transcriber for this iPhone; nil where `SpeechTranscriber` does not run: the editor then has no microphone
    /// button, so nothing is ever asked there. It asks and starts nothing.
    static func available(steps: SpeechSteps = .system) -> SpeechAnalyzerTranscriber? {
        steps.isAvailable() ? SpeechAnalyzerTranscriber(steps: steps) : nil
    }

    func start(locale: Locale) async throws -> AsyncThrowingStream<VoiceEvent, Error> {
        try await listening.start(locale: locale)
    }

    func stop() async {
        await listening.stop()
    }

    func cancel() async {
        await listening.cancel()
    }

    /// The languages for the panel's menu: the installed ones, plus the iPhone's language when `SpeechTranscriber`
    /// supports it (its model downloads on first use). No other downloadable languages.
    static func supportedLocales() async -> [Locale] {
        let installed = await SpeechTranscriber.installedLocales
        let iPhone = await SpeechTranscriber.supportedLocale(equivalentTo: iPhoneLanguage)
        return menuLanguages(installed: installed, iPhone: iPhone)
    }

    /// `installed`, then `iPhone` when it is not one of them.
    static func menuLanguages(installed: [Locale], iPhone: Locale?) -> [Locale] {
        guard let iPhone,
            !installed.contains(where: { $0.identifier(.bcp47) == iPhone.identifier(.bcp47) })
        else { return installed }
        return installed + [iPhone]
    }

    /// The iPhone's language when `SpeechTranscriber` supports it, else English (US).
    static func defaultLocale() async -> Locale {
        let english = Locale(identifier: "en_US")
        if let supported = await SpeechTranscriber.supportedLocale(equivalentTo: iPhoneLanguage) { return supported }
        return await SpeechTranscriber.supportedLocale(equivalentTo: english) ?? english
    }

    /// The first of the user's preferred languages, not the app's own language (the app is in English only).
    private static var iPhoneLanguage: Locale {
        Locale.preferredLanguages.first.map { Locale(identifier: $0) } ?? Locale.current
    }
}

/// The parts of a start that ask the system, so a test can hold or replace them. `.system` is the real one.
struct SpeechSteps: Sendable {
    /// `SpeechTranscriber.isAvailable`.
    var isAvailable: @Sendable () -> Bool
    /// The supported locale for a language, nil when it has none (`SpeechTranscriber.supportedLocale(equivalentTo:)`).
    var resolveLocale: @Sendable (Locale) async -> Locale?
    /// Runs when a run begins its setup, before the model, the analyzer and the microphone: the only way to them. A
    /// throw ends the run with that error. The real one does nothing.
    var beforeSetUp: @Sendable () async throws -> Void

    static let system = SpeechSteps(
        isAvailable: { SpeechTranscriber.isAvailable },
        resolveLocale: { await SpeechTranscriber.supportedLocale(equivalentTo: $0) },
        beforeSetUp: {})
}

/// A wait with an end: a stop always returns.
enum TimeLimit {
    /// `work`'s answer when it ends within `limit`; false when the limit comes first. It never waits longer: a late
    /// `work` goes on alone, and its answer is dropped.
    static func finishes(within limit: Duration, _ work: @escaping @Sendable () async -> Bool) async -> Bool {
        let answer = FirstAnswer()
        return await withCheckedContinuation { continuation in
            answer.wait(with: continuation)
            let timer = Task {
                // A cancelled timer (the work ended) gives no answer.
                guard (try? await Task.sleep(for: limit)) != nil else { return }
                answer.give(false)
            }
            Task {
                let done = await work()
                // The answer first, then the timer's end: a woken timer can never give false before it.
                answer.give(done)
                timer.cancel()
            }
        }
    }

    /// Resumes the waiting caller once, with the first answer.
    private final class FirstAnswer: Sendable {
        private let waiting = Mutex<CheckedContinuation<Bool, Never>?>(nil)

        func wait(with continuation: CheckedContinuation<Bool, Never>) {
            waiting.withLock { $0 = continuation }
        }

        func give(_ answer: Bool) {
            let continuation = waiting.withLock { waiting in
                defer { waiting = nil }
                return waiting
            }
            continuation?.resume(returning: answer)
        }
    }
}

/// Asks for the microphone and speech recognition. Called at the first tap on the microphone button, never before.
enum VoicePermissions {
    /// True only when both are granted. The system asks only the first time; later calls return the user's choice.
    static func request() async -> Bool {
        guard await AVAudioApplication.requestRecordPermission() else { return false }
        let authorized = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            // The system calls this on a queue of its own: the closure is not tied to an actor.
            SFSpeechRecognizer.requestAuthorization { @Sendable status in
                continuation.resume(returning: status == .authorized)
            }
        }
        return authorized
    }
}

/// One listening run at a time. The actor holds the engine, the analyzer and the streams. The audio tap runs on the
/// audio thread outside the actor: it touches only the converter (behind its lock) and the input stream.
private actor SpeechListening {
    /// The parts of one run. Only the actor touches it.
    private final class Run {
        let id: Int
        /// `stops` when the run's start began. Another value: a stop came since, and the run does no more.
        let ticket: Int
        let events: AsyncThrowingStream<VoiceEvent, Error>.Continuation
        var setup: Task<Void, Never>?
        var analyzer: SpeechAnalyzer?
        /// True once the analyzer reads the audio stream: a stop then finalizes, so the last phrase still comes.
        var analyzing = false
        var audio: AsyncStream<AnalyzerInput>.Continuation?
        var results: Task<Void, Never>?
        var engine: AVAudioEngine?
        var audioSessionActive = false

        init(id: Int, ticket: Int, events: AsyncThrowingStream<VoiceEvent, Error>.Continuation) {
            self.id = id
            self.ticket = ticket
            self.events = events
        }
    }

    private let steps: SpeechSteps
    private var run: Run?
    /// A stopped run whose finalize still runs (`end`): `cancel()` cuts it.
    private var finalizing: Run?
    private var runCount = 0
    /// The number of `stop()` calls. A start that sees it change while it waits gives up: a stop always wins.
    private var stops = 0
    /// The longest a stop waits for the analyzer's last phrases.
    private static let stopLimit = Duration.seconds(3)

    init(steps: SpeechSteps) {
        self.steps = steps
    }

    /// A stop that comes while this waits wins: then it returns a stream that is already finished, and it never
    /// turns on the microphone or the audio session.
    func start(locale: Locale) async throws -> AsyncThrowingStream<VoiceEvent, Error> {
        let ticket = stops
        guard steps.isAvailable() else { throw VoiceError.unavailable }
        let supported = await steps.resolveLocale(locale)
        guard stops == ticket else { return Self.finishedStream() }
        guard let supported else { throw VoiceError.unsupportedLanguage }
        // The run before ends first. No await between this loop and the new run: two runs never overlap.
        while run != nil {
            await end(nil)
            guard stops == ticket else { return Self.finishedStream() }
        }
        runCount += 1
        let id = runCount
        let (stream, events) = AsyncThrowingStream.makeStream(of: VoiceEvent.self)
        let current = Run(id: id, ticket: ticket, events: events)
        run = current
        // The listener stopped reading (for example its task was cancelled): stop the microphone too.
        events.onTermination = { [weak self] _ in
            Task { await self?.end(id) }
        }
        current.setup = Task { await self.setUp(id: id, locale: supported) }
        return stream
    }

    func stop() async {
        stops += 1
        await end(nil)
    }

    /// As `stop()`, but nothing is finalized: the microphone stops, the analyzer cancels, and the events end at once.
    /// A stop that still finalizes is cut too: its events end now, its analyzer cancels after the current run's
    /// microphone is off.
    func cancel() async {
        stops += 1
        let late = finalizing
        finalizing = nil
        late?.events.finish()
        late?.results?.cancel()
        await end(nil, finalize: false)
        await late?.analyzer?.cancelAndFinishNow()
    }

    private static func finishedStream() -> AsyncThrowingStream<VoiceEvent, Error> {
        let (stream, events) = AsyncThrowingStream.makeStream(of: VoiceEvent.self)
        events.finish()
        return stream
    }

    /// The run `id` while it is the current one and no stop came since its start.
    private func live(_ id: Int) -> Run? {
        guard let run, run.id == id, run.ticket == stops else { return nil }
        return run
    }

    /// Model, analyzer, then the microphone. After each wait the run may be stopped already: then it does no more.
    private func setUp(id: Int, locale: Locale) async {
        do {
            try await steps.beforeSetUp()
            guard live(id) != nil else { return }
            let transcriber = SpeechTranscriber(locale: locale, preset: SpeechAnalyzerTranscriber.preset)
            try await installModel(for: transcriber, id: id)
            guard live(id) != nil else { return }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw VoiceError.noMicrophone
            }
            guard let current = live(id) else { return }
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            current.analyzer = analyzer
            try await analyzer.prepareToAnalyze(in: format)
            guard live(id) != nil else { return }

            let (inputs, audio) = AsyncStream.makeStream(of: AnalyzerInput.self)
            current.audio = audio
            let events = current.events
            current.results = Task { await self.read(transcriber, run: id, into: events) }
            try await analyzer.start(inputSequence: inputs)
            guard live(id) != nil else { return }
            current.analyzing = true

            try Self.activateAudioSession()
            current.audioSessionActive = true
            let engine = AVAudioEngine()
            current.engine = engine
            let microphone = engine.inputNode.outputFormat(forBus: 0)
            guard microphone.channelCount > 0, microphone.sampleRate > 0,
                let converter = BufferConverter(from: microphone, to: format)
            else { throw VoiceError.noMicrophone }
            engine.inputNode.installTap(
                onBus: 0, bufferSize: 4096, format: microphone, block: converter.tap(into: audio))
            engine.prepare()
            try engine.start()
        } catch {
            await end(id, error: error)
        }
    }

    /// Downloads the language's speech model when it is not on this iPhone yet, with its progress.
    private func installModel(for transcriber: SpeechTranscriber, id: Int) async throws {
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]),
            let events = live(id)?.events
        else { return }
        events.yield(.downloading(0))
        let progress = request.progress
        try await withThrowingTaskGroup(of: Void.self) { group in
            // The progress, 4 times a second, until the download ends or the run stops.
            group.addTask {
                while true {
                    try await Task.sleep(for: .milliseconds(250))
                    events.yield(.downloading(progress.fractionCompleted))
                }
            }
            try await request.downloadAndInstall()
            group.cancelAll()
        }
        events.yield(.downloading(1))
    }

    /// The transcriber's results as events: a final result is a phrase, any other result is volatile text.
    private nonisolated func read(
        _ transcriber: SpeechTranscriber, run id: Int, into events: AsyncThrowingStream<VoiceEvent, Error>.Continuation
    ) async {
        var failure: Error?
        do {
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                events.yield(result.isFinal ? .phrase(text) : .volatile(text))
            }
        } catch {
            failure = error
        }
        events.finish(throwing: failure)
        // The results ended without a stop (an analyzer error): stop the microphone too.
        await end(id, error: failure, waitForResults: false)
    }

    /// Ends the run `id` (the current run when nil). The microphone stops at once; then the analyzer finalizes what
    /// it already heard, so the last phrase still comes; then the events end. With an error, or without `finalize`
    /// (a cancel), the events end at once.
    private func end(_ id: Int?, error: Error? = nil, waitForResults: Bool = true, finalize: Bool = true) async {
        guard let current = run, id == nil || current.id == id else { return }
        run = nil
        if let error { current.events.finish(throwing: error) }
        current.setup?.cancel()
        if let engine = current.engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        current.audio?.finish()
        if current.audioSessionActive { Self.deactivateAudioSession() }
        // Finalize only a run that is reading audio without an error; else cancel, so nothing waits for audio that
        // never comes. The finalize and the last results get `stopLimit`; a finalize that fails (for example in a
        // cancelled task) or takes longer cancels too, so a stop always returns.
        var finalized = false
        if let analyzer = current.analyzer {
            if current.analyzing, error == nil, finalize {
                let results = waitForResults ? current.results : nil
                finalizing = current
                defer { if finalizing === current { finalizing = nil } }
                finalized = await TimeLimit.finishes(within: Self.stopLimit) {
                    do {
                        try await analyzer.finalizeAndFinishThroughEndOfInput()
                    } catch {
                        return false
                    }
                    // The last finished phrases go out before the stream ends.
                    await results?.value
                    return true
                }
            }
            if !finalized { await analyzer.cancelAndFinishNow() }
        }
        if !finalized { current.results?.cancel() }
        current.events.finish()
    }

    /// Recording only, while the panel listens.
    private static func activateAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private static func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Converts the microphone's buffers to the analyzer's format, in memory. The tap calls it on the audio thread; the
/// lock keeps the converter to one caller at a time.
private final class BufferConverter: @unchecked Sendable {
    private let lock = NSLock()
    /// Guarded by `lock`.
    private let converter: AVAudioConverter

    init?(from input: AVAudioFormat, to output: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: input, to: output) else { return nil }
        // No priming frames: the first words are not cut or delayed.
        converter.primeMethod = .none
        self.converter = converter
    }

    /// The tap block: each buffer, converted, goes to `audio`. A buffer that cannot be converted is skipped.
    func tap(into audio: AsyncStream<AnalyzerInput>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in
            guard let converted = self.convert(buffer) else { return }
            audio.yield(AnalyzerInput(buffer: converted))
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        lock.withLock {
            let input = converter.inputFormat
            let output = converter.outputFormat
            if input == output { return buffer }
            let frames = (Double(buffer.frameLength) * output.sampleRate / input.sampleRate).rounded(.up)
            guard frames > 0,
                let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(frames))
            else { return nil }
            var given = false
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, inputStatus in
                if given {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                given = true
                inputStatus.pointee = .haveData
                return buffer
            }
            return status == .error ? nil : converted
        }
    }
}
