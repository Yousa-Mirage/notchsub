import AppKit
import Foundation
import Observation
import os

/// Manages the audio → text → translation → UI flow.
@MainActor
final class AppController {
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

    private let engines = TranscriptionEngineFactory()
    private let buffer = SampleBuffer()
    /// The system audio capture: start/stop, restarts, retries, watchdog, sleep and wake.
    private let capture: SystemCaptureSession
    /// The engine for `transcriptionPlan`; `nil` while it is being prepared or if that failed.
    private var transcriber: (any TranscriptionEngine)?
    private var transcriptionPlan: TranscriptionPlan?
    private var transcriptionTask: Task<Void, Never>?
    private var planTask: Task<Void, Never>?
    /// Prepares the engine for `transcriptionPlan`; `nil` when done.
    private var loadTask: Task<Void, Never>?
    /// Current partial result (with timestamps); saved as the last sentence when listening stops.
    private var partialSegment: TranscriptSegment?
    /// Optional microphone "me" channel (see `MicrophoneChannel`).
    private lazy var microphone = MicrophoneChannel(settings: settings, store: store, recorder: recorder) { [weak self, engines] buffer in
        // Apple Speech when available, so two Whisper pipelines don't compete for the Neural Engine; otherwise it shares
        // the system channel's Whisper model and `WhisperEngine` serializes the two pipelines.
        engines.makeMicrophoneEngine(locale: self?.microphoneLocale, buffer: buffer)
    }
    /// Apple Speech locale for the microphone channel (`nil`: share Whisper); set with the system plan in `loadModel()`.
    private var microphoneLocale: Locale?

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
        capture.delegate = self
    }

    func bootstrap() {
        translation.start()
        Task { await translator.loadTargetLanguages() }
        loadModel()
    }

    // MARK: - Model

    /// Prepares the transcription engine for the current settings (engine, spoken language, Whisper model).
    /// Whisper is loaded only when it is selected or Apple Speech can't handle the spoken language.
    func loadModel() {
        planTask?.cancel()
        let request = TranscriptionEngineFactory.Request(settings: settings)
        let engines = engines
        planTask = Task { [weak self] in
            let plan = await engines.plan(for: request)
            let microphoneLocale = await engines.microphoneLocale(systemPlan: plan, language: request.language)
            guard let self, !Task.isCancelled else { return }
            store.transcriptionFallback = plan.fallback
            self.microphoneLocale = microphoneLocale
            if plan == transcriptionPlan, transcriber != nil || loadTask != nil {
                // Same engine (ready or being prepared); only the language passed to it may have changed.
                if transcriber != nil, store.isCapturing {
                    startTranscription()
                    microphone.engineChanged()
                }
                return
            }
            switchEngine(to: plan)
        }
    }

    private func switchEngine(to plan: TranscriptionPlan) {
        let resume = store.wantsListening
        capture.stop()
        store.wantsListening = resume
        loadTask?.cancel()
        transcriber = nil
        transcriptionPlan = plan
        store.engineState = .loading
        let engines = engines
        let buffer = buffer
        let endpoint = ModelHub.endpoint(from: settings.modelEndpoint)
        loadTask = Task { [weak self] in
            let result: Result<any TranscriptionEngine, Error>
            do {
                result = .success(try await engines.makeEngine(for: plan, buffer: buffer, endpoint: endpoint) { state in
                    Task { @MainActor in
                        guard let self, self.transcriber == nil else { return }
                        self.store.engineState = state
                    }
                })
            } catch {
                result = .failure(error)
            }
            // A newer plan replaced this one.
            guard let self, !Task.isCancelled else { return }
            loadTask = nil
            switch result {
            case let .success(engine):
                transcriber = engine
                store.engineState = .ready
                if store.wantsListening { capture.start() }
            case let .failure(error):
                store.engineState = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Listening

    func startListening() {
        store.wantsListening = true
        store.clearTransientNotices()
        capture.listeningStarted()
        if transcriber != nil { capture.start() }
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
        transcriptionTask?.cancel()
        guard let transcriber else { return }
        let language = settings.source.recognitionCode
        let events = TranscriptionEvents(
            partial: { [weak self] segment in
                Task { @MainActor in self?.updatePartial(segment) }
            },
            confirmed: { [weak self] segment in
                Task { @MainActor in self?.confirm(segment) }
            },
            error: { [weak self] message in
                Task { @MainActor in self?.store.post(message, from: .transcription) }
            }
        )
        transcriptionTask = Task.detached(priority: .userInitiated) {
            await transcriber.run(language: language, events: events)
        }
    }

    // MARK: - Subtitle flow

    private func updatePartial(_ segment: TranscriptSegment?) {
        // A flagged partial result is not shown (it is still saved as the last sentence when listening stops).
        let visible = segment?.flags.isEmpty ?? true
        let text = visible ? segment?.text ?? "" : ""
        let language = segment?.language
        guard store.isCapturing || text.isEmpty else { return }
        partialSegment = segment
        store.partialOriginal = text
        guard !text.isEmpty else {
            store.partialTranslation = nil
            return
        }
        let needs = translation.partialNeedsTranslation(detectedLanguage: language)
        store.partialNeedsTranslation = needs
        guard needs else { return }
        translation.translatePartial(text) { [weak store] translation in
            guard let store, !store.partialOriginal.isEmpty, let translation else { return }
            store.partialTranslation = translation
        }
    }

    private func confirm(_ segment: TranscriptSegment) {
        microphone.noteRemote(segment)
        guard segment.flags.isEmpty else {
            // Suspected hallucination etc.: only save, neither show nor translate.
            recorder?.record(segment)
            if partialSegment?.text == segment.text { clearPartial() }
            return
        }
        let text = segment.text
        let needs = translation.lineNeedsTranslation(detectedLanguage: segment.language)
        var line = SubtitleLine(original: text, translation: nil, needsTranslation: needs)
        // If the partial translation belongs to the same text, show it until the final translation arrives.
        if needs, store.partialOriginal == text { line.translation = store.partialTranslation }
        store.appendConfirmed(line)
        if store.partialOriginal == text { clearPartial() }
        let id = line.id
        let segmentId = recorder?.record(segment, id: id)
        guard needs else { return }
        translation.translate(text, lineID: id, segmentId: segmentId)
    }

    private func clearPartial() {
        partialSegment = nil
        store.clearPartial()
    }

    // MARK: - Settings changes

    func languagesChanged() {
        translation.reconfigure()
        // The spoken language can change the engine (Apple Speech locale, or the Whisper fallback).
        loadModel()
    }

    /// The translation engine or the LLM service configuration changed.
    func translationEngineChanged() {
        translation.reconfigure()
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

extension AppController: SystemCaptureSessionDelegate {
    var captureCanStart: Bool { transcriber != nil }

    func captureWillStart() {
        guard let transcriber else { return }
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
        transcriptionTask?.cancel()
        transcriptionTask = nil
    }

    func captureSourceDidStop() {
        microphone.stop()
    }

    func captureDidStop() {
        // Move the half-finished text on screen to a final line.
        if let partial = partialSegment {
            confirm(partial)
        }
        clearPartial()
    }

    func captureGaveUp() {
        stopListening()
    }
}
