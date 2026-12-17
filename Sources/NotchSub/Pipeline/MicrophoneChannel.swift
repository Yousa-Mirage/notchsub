import Foundation
import Observation

/// The optional microphone "me" channel: its own capture, `SampleBuffer` and transcription engine, recorded with
/// `channel: .me` on the same session timeline as the system audio.
///
/// It runs only while the system capture runs (`start(sessionSeconds:)` … `stop()`), "Transcribe my microphone" is on,
/// and microphone permission is granted. Turning the setting on or off while listening starts or stops it.
///
/// "Me" sentences are not translated: the user knows what they said, it keeps the translator (and an LLM's cost or
/// network traffic) for the other side, and the notch stays readable. Sentences that repeat what the other side said
/// at the same time are flagged `.echo` (saved, not shown), see `EchoDetector`.
@MainActor
final class MicrophoneChannel {
    /// Creates the engine that transcribes the microphone buffer.
    typealias EngineFactory = (SampleBuffer) -> any TranscriptionEngine

    private let settings: AppSettings
    private let store: SubtitleStore
    private let recorder: MeetingRecorder?
    private let makeEngine: EngineFactory
    private let capture: MicrophoneCapture
    private let buffer = SampleBuffer()
    /// Maps microphone buffer time to the session timeline.
    let clock = ChannelClockAnchor()
    private var engine: (any TranscriptionEngine)?
    private var transcriptionTask: Task<Void, Never>?
    private var echo = EchoDetector()
    /// Current partial result (channel time); saved as the last sentence when the channel stops.
    private var partialSegment: TranscriptSegment?
    /// Session buffer position, set while the system capture runs.
    private var sessionSeconds: (@Sendable () -> TimeInterval)?
    private var settingObserver: ChangeObserver<Bool>?
    private(set) var isRunning = false

    init(
        settings: AppSettings,
        store: SubtitleStore,
        recorder: MeetingRecorder?,
        capture: MicrophoneCapture = MicrophoneCapture(),
        makeEngine: @escaping EngineFactory
    ) {
        self.settings = settings
        self.store = store
        self.recorder = recorder
        self.capture = capture
        self.makeEngine = makeEngine
        observeSetting()
    }

    // MARK: - Lifecycle (driven by ListeningController)

    /// The system capture started or restarted. `sessionSeconds` returns the system buffer's position (seconds),
    /// the timeline `MeetingRecorder` records on.
    func start(sessionSeconds: @escaping @Sendable () -> TimeInterval) {
        self.sessionSeconds = sessionSeconds
        // The system stream may have had a gap (output device changed): re-anchor with the next microphone audio.
        clock.invalidate()
        update()
    }

    /// The system capture stopped; stops the microphone too.
    func stop() {
        sessionSeconds = nil
        update()
        echo.reset()
    }

    /// The spoken language or the engine choice changed: restart transcription with a new engine.
    func engineChanged() {
        guard isRunning else { return }
        engine = nil
        startTranscription()
    }

    /// A confirmed system-audio sentence (session timeline). Earlier "me" sentences that repeat it are flagged as echo.
    func noteRemote(_ segment: TranscriptSegment) {
        guard settings.transcribeMicrophone else { return }
        let echoes = echo.addRemote(EchoDetector.Entry(id: UUID(), text: segment.text, start: segment.start, end: segment.end))
        for id in echoes {
            recorder?.addFlags(.echo, to: id)
            store.removeLine(id)
        }
    }

    // MARK: - Running

    private func observeSetting() {
        let settings = settings
        settingObserver = ChangeObserver({ settings.transcribeMicrophone }) { [weak self] _ in self?.update() }
    }

    private func update() {
        guard settings.transcribeMicrophone else {
            end()
            // Turned off: its problems no longer matter.
            store.clear(.microphone)
            return
        }
        guard sessionSeconds != nil else {
            end()
            return
        }
        guard MicrophonePermission.current == .granted else {
            end()
            store.post(
                String(localized: "Microphone access is off, so only the other side is transcribed. Allow NotchSub in System Settings → Privacy & Security → Microphone, or turn off “Transcribe my microphone”."),
                from: .microphone,
                action: .openMicrophoneSettings
            )
            return
        }
        begin()
    }

    private func begin() {
        store.speakerEchoHint = OutputRoute.isUsingBuiltInSpeakers()
        guard !isRunning, let sessionSeconds else { return }
        buffer.clear()
        clock.invalidate()
        let buffer = buffer
        let clock = clock
        let sampleRate = SystemAudioCapture.targetSampleRate
        capture.onSamples = { samples in
            buffer.append(samples)
            clock.update(channelSeconds: Double(buffer.totalCount()) / sampleRate, sessionSeconds: sessionSeconds)
        }
        capture.onRestart = { clock.invalidate() }
        capture.onError = { [weak self] message in
            Task { @MainActor in
                guard let self else { return }
                self.end()
                self.store.post(message, from: .microphone)
            }
        }
        do {
            try capture.start()
        } catch {
            store.speakerEchoHint = false
            store.post(String(localized: "Couldn’t start the microphone: \(error.localizedDescription)"), from: .microphone)
            return
        }
        store.clear(.microphone)
        isRunning = true
        startTranscription()
    }

    private func end() {
        store.speakerEchoHint = false
        guard isRunning else { return }
        isRunning = false
        transcriptionTask?.cancel()
        transcriptionTask = nil
        capture.stop()
        buffer.clear()
        engine = nil
        // Save the half-finished sentence, like the system channel does.
        if let partial = partialSegment { handleConfirmed(partial) }
        partialSegment = nil
    }

    private func startTranscription() {
        transcriptionTask?.cancel()
        let engine = engine ?? makeEngine(buffer)
        self.engine = engine
        let language = settings.source.recognitionCode
        let events = TranscriptionEvents(
            partial: { [weak self] segment in
                Task { @MainActor in
                    guard let self, self.isRunning else { return }
                    self.partialSegment = segment
                }
            },
            confirmed: { [weak self] segment in
                Task { @MainActor in self?.handleConfirmed(segment) }
            },
            error: { [weak self] message in
                Task { @MainActor in self?.store.post(message, from: .microphone) }
            }
        )
        transcriptionTask = Task.detached(priority: .userInitiated) {
            await engine.run(language: language, events: events)
        }
    }

    // MARK: - Sentences

    /// A confirmed microphone sentence (channel time): moves it onto the session timeline, checks for echo,
    /// records it as `.me` and shows it in the notch unless flagged.
    func handleConfirmed(_ channelSegment: TranscriptSegment) {
        if partialSegment?.text == channelSegment.text { partialSegment = nil }
        guard let clock = clock.current else { return }
        var segment = clock.toSession(channelSegment)
        let line = SubtitleLine(original: segment.text, translation: nil, needsTranslation: false, channel: .me)
        if segment.flags.isEmpty,
           echo.checkMine(EchoDetector.Entry(id: line.id, text: segment.text, start: segment.start, end: segment.end)) {
            segment.flags.insert(.echo)
        }
        recorder?.record(segment, id: line.id, channel: .me)
        guard segment.flags.isEmpty else { return }
        store.appendConfirmed(line)
    }
}
