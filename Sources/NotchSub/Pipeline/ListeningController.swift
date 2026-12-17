import AppKit
import Foundation
import Observation
import os

/// Starts and stops listening, and wires the parts of the audio → text → translation → UI flow together.
@MainActor
final class ListeningController {
    let settings: AppSettings
    let store = SubtitleStore()
    let translator = AppleTranslator()
    /// Meeting-notes database; `nil` if it failed to open (subtitles still work, they just are not saved).
    let database: AppDatabase?
    private let recorder: MeetingRecorder?
    /// LLM service profiles; `nil` if the database cannot be opened (only Apple translation is available).
    let catalog: LLMProfileCatalog?
    /// Apple vs LLM translation of the subtitles.
    let translation: TranslationCoordinator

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

    /// Id of the session being recorded (it cannot be deleted from the meeting-notes window).
    nonisolated var activeSessionId: UUID? { recorder?.currentSession?.id }

    init(settings: AppSettings) {
        self.settings = settings

        do {
            let database = try AppDatabase.openOnDisk()
            try database.closeUnfinishedSessions()
            self.database = database
            recorder = MeetingRecorder(database: database)
        } catch {
            database = nil
            recorder = nil
            store.post(String(localized: "Couldn’t open the meeting records database: \(error.localizedDescription)"), from: .database)
        }
        catalog = database.map { LLMProfileCatalog(store: LLMProfileStore(database: $0)) }
        translation = TranslationCoordinator(
            settings: settings, store: store, apple: translator, catalog: catalog, database: database, recorder: recorder
        )
        recorder?.onError = { [weak store] message in
            Task { @MainActor in store?.post(message, from: .recording) }
        }
        capture = SystemCaptureSession(source: SystemAudioCapture(), buffer: buffer, recorder: recorder, store: store)
        engines = EngineCoordinator(settings: settings, store: store, buffer: buffer)
        subtitles = SubtitleFlow(store: store, recorder: recorder, translation: translation)
        capture.delegate = self
        engines.delegate = self
        subtitles.onConfirmed = { [weak self] segment in self?.microphone.noteRemote(segment) }
    }

    func bootstrap() {
        translation.start()
        Task { await translator.loadTargetLanguages() }
        engines.reload()
        observeSettings()
    }

    /// Temporary hook for the Manage Models sheet.
    func reloadEngine() {
        engines.reload()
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
        meetingEnded(endedSession)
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

    // MARK: - Meeting summaries

    /// Post-meeting summaries; `nil` when the database can't be opened.
    private(set) lazy var summaries: MeetingSummaryService? = database.flatMap { database in
        catalog.map { MeetingSummaryService(database: database, catalog: $0, settings: settings) }
    }

    /// Hands a session that just ended to the summary service, which decides whether to summarize it automatically
    /// (after the session's LLM translations still streaming have finished).
    private func meetingEnded(_ sessionId: UUID?) {
        guard let sessionId else { return }
        summaries?.sessionEnded(sessionId) { [weak self] in self?.translation.hasStreamingTranslations ?? false }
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
