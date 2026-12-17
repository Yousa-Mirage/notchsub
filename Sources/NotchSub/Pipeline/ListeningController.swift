import Foundation

/// Starts and stops listening, and wires the parts of the audio → text → translation → UI flow together.
@MainActor
final class ListeningController {
    private let settings: AppSettings
    private let store: SubtitleStore
    private let recorder: MeetingRecorder?
    /// Apple vs LLM translation of the subtitles.
    private let translation: TranslationCoordinator

    private let buffer = SampleBuffer()
    /// Chooses and loads the transcription engines.
    private let engines: EngineCoordinator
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

    /// Called with the id of a recorded session once listening stops.
    var onSessionEnded: ((UUID) -> Void)?

    init(
        settings: AppSettings,
        store: SubtitleStore,
        translation: TranslationCoordinator,
        recorder: MeetingRecorder?,
        models: ModelManager,
        speechAssets: SpeechAssetManager
    ) {
        self.settings = settings
        self.store = store
        self.translation = translation
        self.recorder = recorder
        capture = SystemCaptureSession(source: SystemAudioCapture(), buffer: buffer, recorder: recorder, store: store)
        engines = EngineCoordinator(
            settings: settings, store: store, buffer: buffer, models: models, speechAssets: speechAssets
        )
        subtitles = SubtitleFlow(store: store, recorder: recorder, translation: translation)
        capture.delegate = self
        engines.delegate = self
        subtitles.onConfirmed = { [weak self] segment in self?.microphone.noteRemote(segment) }
    }

    /// Loads the engines and starts reacting to settings changes.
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

    func startListening() {
        store.wantsListening = true
        store.clearTransientNotices()
        capture.listeningStarted()
        if engines.transcriber != nil { capture.start() }
    }

    func stopListening() {
        let endedSession = recorder?.currentSession?.id
        store.wantsListening = false
        capture.cancelRetry()
        capture.stop()
        recorder?.end()
        if let endedSession { onSessionEnded?(endedSession) }
    }

    func toggleListening() {
        store.wantsListening ? stopListening() : startListening()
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

    func captureGaveUp() {
        stopListening()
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
}
