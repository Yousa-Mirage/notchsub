import Foundation

/// What `ListeningController` needs from the engine coordinator (`EngineCoordinator`; a fake in tests).
@MainActor
protocol EngineCoordinating: AnyObject {
    var delegate: EngineCoordinatorDelegate? { get set }
    /// The ready engine for the current settings; `nil` while it is being prepared or if that failed.
    var transcriber: (any TranscriptionEngine)? { get }
    /// The settings changed: choose the engine again.
    func reload()
    /// The user wants to listen: load the engine if it isn't ready or loading.
    func prepare()
    /// Free the engine's memory after a long idle stretch (it loads again at the next `prepare()`).
    func unloadIdleEngine()
    func makeMicrophoneEngine(buffer: SampleBuffer) -> any TranscriptionEngine
}

extension EngineCoordinator: EngineCoordinating {}

/// Starts, pauses, resumes and ends listening, and wires the parts of the audio → text → translation → UI flow
/// together.
///
/// A meeting is one recorded session: Start begins it, Pause stops the capture and transcription but keeps the
/// session open, Resume continues the same session, and End Meeting closes it (and only then is it handed to
/// `onSessionEnded`, which may summarize it). The session timeline is the system buffer's sample count, which stands
/// still while paused, so a paused stretch leaves no gap in the timeline or the audio archive (like sleep, see
/// `SystemCaptureSession.suspend()`).
@MainActor
final class ListeningController {
    private let settings: AppSettings
    private let store: SubtitleStore
    private let recorder: MeetingRecorder?
    /// Apple vs LLM translation of the subtitles.
    private let translation: TranslationCoordinator

    private let buffer: SampleBuffer
    /// Chooses and loads the transcription engines.
    private let engines: any EngineCoordinating
    /// The system audio capture: start/stop, restarts, retries, watchdog, sleep and wake.
    private let capture: SystemCaptureSession
    /// Transcription → subtitle lines, records and translations of the system channel.
    private let subtitles: SubtitleFlow
    /// Optional microphone "me" channel (see `MicrophoneChannel`).
    private lazy var microphone = MicrophoneChannel(settings: settings, store: store, recorder: recorder) { [engines] buffer in
        engines.makeMicrophoneEngine(buffer: buffer)
    }

    /// Reactions to settings changes.
    private var settingsObservers: [AnyObject] = []
    /// How long after a meeting ended the engine is unloaded (Whisper takes ~170 MB or more while loaded).
    nonisolated static let idleUnloadDelay: Duration = .seconds(15 * 60)
    private let idleUnloadDelay: Duration
    private var idleUnloadTask: Task<Void, Never>?
    /// The meeting was paused when the user last pressed Start (so it is still paused if listening can't start).
    private var resumingPausedMeeting = false

    /// Called with the id of a recorded session once the user ends the meeting (not on pause, not on quit).
    var onSessionEnded: ((UUID) -> Void)?

    convenience init(
        settings: AppSettings,
        store: SubtitleStore,
        translation: TranslationCoordinator,
        recorder: MeetingRecorder?,
        models: ModelManager,
        speechAssets: SpeechAssetManager
    ) {
        let buffer = SampleBuffer()
        self.init(
            settings: settings, store: store, translation: translation, recorder: recorder, buffer: buffer,
            engines: EngineCoordinator(settings: settings, store: store, buffer: buffer, models: models, speechAssets: speechAssets),
            source: SystemAudioCapture()
        )
    }

    /// - Parameters:
    ///   - buffer: the system channel's buffer, which `engines` transcribes and `source` fills.
    ///   - tunables: thresholds of the capture's watchdog and retries.
    init(
        settings: AppSettings,
        store: SubtitleStore,
        translation: TranslationCoordinator,
        recorder: MeetingRecorder?,
        buffer: SampleBuffer,
        engines: any EngineCoordinating,
        source: any SystemAudioSource,
        tunables: CaptureTunables = .standard,
        otherProcessPlaying: @escaping () -> Bool = OutputActivity.isOtherProcessPlaying,
        idleUnloadDelay: Duration = ListeningController.idleUnloadDelay
    ) {
        self.idleUnloadDelay = idleUnloadDelay
        self.settings = settings
        self.store = store
        self.translation = translation
        self.recorder = recorder
        self.buffer = buffer
        self.engines = engines
        capture = SystemCaptureSession(
            source: source, buffer: buffer, recorder: recorder, store: store, tunables: tunables,
            otherProcessPlaying: otherProcessPlaying
        )
        subtitles = SubtitleFlow(store: store, recorder: recorder, translation: translation)
        capture.delegate = self
        engines.delegate = self
        subtitles.onConfirmed = { [weak self] segment in self?.microphone.noteRemote(segment) }
    }

    /// Works out the engine (it loads at the first Start) and starts reacting to settings changes.
    func bootstrap() {
        engines.reload()
        observeSettings()
    }

    // MARK: - Settings changes

    private func observeSettings() {
        let settings = settings
        settingsObservers = [
            // The spoken language can change the engine (Apple Speech locale, or the Whisper fallback), and is part
            // of the translation (Apple's language pair, the LLM prompt).
            ChangeObserver({ [settings.sourceLanguage, settings.transcriptionEngine.rawValue, settings.modelVariant] }) { [weak self] _ in
                self?.engines.reload()
                self?.translation.reconfigure()
            },
            // The target language and the translation engine concern only the translation.
            ChangeObserver({ [settings.targetLanguage, settings.translationEngine.storageValue] }) { [weak self] _ in
                self?.translation.reconfigure()
            },
        ]
    }

    // MARK: - Listening

    /// Starts a meeting, or resumes the paused one (the recorded session continues, see `captureWillStart()`).
    func startListening() {
        guard !store.wantsListening else { return }
        idleUnloadTask?.cancel()
        resumingPausedMeeting = store.isPaused
        store.wantsListening = true
        store.isPaused = false
        store.clearTransientNotices()
        capture.listeningStarted()
        if engines.transcriber != nil {
            capture.start()
        } else {
            // The capture starts when the engine is ready (`engineDidBecomeReady`).
            engines.prepare()
        }
    }

    /// Stops capturing and transcribing but keeps the meeting open, so `startListening()` continues it. The
    /// half-finished sentences are saved.
    func pauseListening() {
        guard store.wantsListening else { return }
        store.wantsListening = false
        store.isPaused = true
        stopCapture()
    }

    /// Pause while listening; start (or resume) otherwise.
    func togglePause() {
        store.wantsListening ? pauseListening() : startListening()
    }

    /// Ends the meeting: stops listening if it still runs, closes the recorded session and hands it to
    /// `onSessionEnded` (the automatic summary). Does nothing when no meeting is open.
    func endMeeting() {
        guard let endedSession = finishMeeting() else { return }
        onSessionEnded?(endedSession)
    }

    /// The app quits: closes the meeting like `endMeeting()` but without `onSessionEnded` (a summary couldn't finish
    /// before the app exits; it can be made later in Meeting Records). Wait for `recorder.flush()` before exiting.
    func endMeetingForQuit() {
        _ = finishMeeting()
    }

    /// Whether a meeting is open: listening, or paused.
    var hasOpenMeeting: Bool { store.phase != .idle }

    /// Stops listening and closes the session; returns the id of the session that ended, if one was recorded.
    private func finishMeeting() -> UUID? {
        guard hasOpenMeeting || recorder?.currentSession != nil else { return nil }
        let endedSession = recorder?.currentSession?.id
        store.wantsListening = false
        store.isPaused = false
        stopCapture()
        recorder?.end()
        scheduleIdleUnload()
        return endedSession
    }

    /// Unloads the engine if no meeting starts within `idleUnloadDelay`.
    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        let delay = idleUnloadDelay
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, store.phase == .idle else { return }
            engines.unloadIdleEngine()
        }
    }

    private func stopCapture() {
        capture.cancelRetry()
        capture.stop()
    }

    private func startTranscription() {
        guard let transcriber = engines.transcriber else {
            subtitles.stop()
            return
        }
        subtitles.start(transcriber, language: settings.source.recognitionCode)
    }
}

// MARK: - System capture

extension ListeningController: SystemCaptureSessionDelegate {
    var captureCanStart: Bool { engines.transcriber != nil }

    func captureWillStart() {
        guard let transcriber = engines.transcriber else { return }
        // Create the session before capture starts so the session start, the audio archive start and the transcription buffer sample count line up exactly.
        recorder?.begin(
            originSeconds: Double(buffer.totalCount()) / SystemAudioCapture.targetSampleRate,
            sourceLanguage: settings.source.recognitionCode,
            targetLanguage: settings.target.code,
            asrEngine: transcriber.engineID,
            asrModel: transcriber.modelID,
            archiveAudio: settings.archiveAudio
        )
    }

    func captureDidStart() {
        startTranscription()
        let buffer = buffer
        microphone.start { Double(buffer.totalCount()) / SystemAudioCapture.targetSampleRate }
    }

    func captureWillStop() {
        subtitles.stop()
    }

    func captureSourceDidStop() {
        microphone.stop()
    }

    func captureDidStop() {
        subtitles.finishPartial()
    }

    /// The capture can't be restarted (the error stays on screen): pause, so the meeting stays one record and the
    /// user can resume once the device is back, or end it.
    func captureGaveUp() {
        pauseListening()
    }
}

// MARK: - Engines

extension ListeningController: EngineCoordinatorDelegate {
    func engineWillSwitch() {
        let resume = store.wantsListening
        capture.stop()
        store.wantsListening = resume
    }

    func engineDidBecomeReady() {
        capture.start()
    }

    func engineLanguageMayHaveChanged() {
        startTranscription()
        microphone.engineChanged()
    }

    /// Start was pressed but the model must be downloaded first: go back to where the meeting was (idle, or
    /// paused) and say how to set it up.
    func engineUnavailable(_ problem: EngineUnavailable) {
        guard store.wantsListening else { return }
        store.wantsListening = false
        store.isPaused = resumingPausedMeeting
        store.post(problem.localizedDescription, from: .engine, action: .setUpSpeechRecognition)
    }
}
