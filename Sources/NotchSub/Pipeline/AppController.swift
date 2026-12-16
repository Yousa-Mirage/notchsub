import Foundation
import Observation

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
    let profileStore: LLMProfileStore?
    /// LLM translation for the current profile; pauses itself (falling back to Apple Translation) when the service fails.
    private var llmRouter: LLMTranslationRouter?
    /// Subtitle lines currently being translated by the LLM via streaming; removed once done, so late streaming chunks never overwrite the final translation.
    private var streamingLines: Set<UUID> = []
    /// The error message shown when LLM translation was stopped by a configuration problem; cleared with the configuration.
    private var llmErrorMessage: String?
    private var llmResumedNoticeTask: Task<Void, Never>?
    private let network = NetworkPathMonitor()
    /// Last reported network path state; `nil` until the monitor reports.
    private var networkAvailable: Bool?

    private let engines = TranscriptionEngineFactory()
    private let capture = SystemAudioCapture()
    private let buffer = SampleBuffer()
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
            store.errorMessage = String(localized: "Couldn’t open the meeting records database: \(error.localizedDescription)")
        }
        profileStore = database.map { LLMProfileStore(database: $0) }
        recorder?.onError = { [weak store] message in
            Task { @MainActor in store?.errorMessage = message }
        }

        let buffer = buffer
        let recorder = recorder
        capture.onSamples = { samples in
            buffer.append(samples)
            recorder?.appendAudio(samples)
        }
        capture.onLevel = { [weak store] level in
            Task { @MainActor in store?.level = level }
        }
        capture.onDefaultOutputChanged = { [weak self] in
            Task { @MainActor in self?.restartCaptureIfNeeded() }
        }
    }

    func bootstrap() {
        translator.configure(source: settings.source, target: settings.target)
        configureLLM()
        network.start { [weak self] available in
            Task { @MainActor in self?.networkChanged(available: available) }
        }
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
        stopCapture()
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
                if store.wantsListening { startCapture() }
            case let .failure(error):
                store.engineState = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Listening

    func startListening() {
        store.wantsListening = true
        store.errorMessage = nil
        if transcriber != nil { startCapture() }
    }

    func stopListening() {
        store.wantsListening = false
        stopCapture()
        recorder?.end()
    }

    func toggleListening() {
        store.wantsListening ? stopListening() : startListening()
    }

    private func startCapture() {
        guard !store.isCapturing, let transcriber else { return }
        buffer.clear()
        // Switching models or output devices restarts capture, but it remains the same session.
        // Create the session before capture starts so the session start, the audio archive start and the transcription buffer sample count line up exactly.
        recorder?.begin(
            originSeconds: Double(buffer.totalCount()) / SystemAudioCapture.targetSampleRate,
            sourceLanguage: settings.source.recognitionCode,
            targetLanguage: settings.target.code,
            asrEngine: transcriber.engineID,
            asrModel: transcriber.modelID,
            archiveAudio: settings.archiveAudio
        )
        do {
            try capture.start()
        } catch {
            store.errorMessage = error.localizedDescription
            return
        }
        store.isCapturing = true
        startTranscription()
        let buffer = buffer
        microphone.start { Double(buffer.totalCount()) / SystemAudioCapture.targetSampleRate }
    }

    private func stopCapture() {
        transcriptionTask?.cancel()
        transcriptionTask = nil
        capture.stop()
        microphone.stop()
        buffer.clear()
        store.isCapturing = false
        store.level = 0
        // Move the half-finished text on screen to a final line.
        if let partial = partialSegment {
            confirm(partial)
        }
        clearPartial()
    }

    private func restartCaptureIfNeeded() {
        guard store.isCapturing else { return }
        transcriptionTask?.cancel()
        capture.stop()
        store.isCapturing = false
        startCapture()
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
                Task { @MainActor in self?.store.errorMessage = message }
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
        let needs = translator.needsTranslation(detectedLanguage: language)
        store.partialNeedsTranslation = needs
        guard needs else { return }
        translator.translatePartial(text) { [weak store] translation in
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
        let needs = llmRouter != nil
            ? translator.differsFromTarget(detectedLanguage: segment.language)
            : translator.needsTranslation(detectedLanguage: segment.language)
        var line = SubtitleLine(original: text, translation: nil, needsTranslation: needs)
        // If the partial translation belongs to the same text, show it until the final translation arrives.
        if needs, store.partialOriginal == text { line.translation = store.partialTranslation }
        store.appendConfirmed(line)
        if store.partialOriginal == text { clearPartial() }
        let id = line.id
        let segmentId = recorder?.record(segment, id: id)
        guard needs else { return }
        if let llmRouter {
            translateWithLLM(llmRouter, text: text, lineID: id, segmentId: segmentId)
        } else {
            translateWithApple(text, lineID: id, segmentId: segmentId)
        }
    }

    private func clearPartial() {
        partialSegment = nil
        store.clearPartial()
    }

    private func translateWithApple(_ text: String, lineID id: UUID, segmentId: UUID?) {
        let recorder = recorder
        let requested = ContinuousClock.now
        translator.translate(text) { [weak store] result in
            guard let result else { return }
            store?.setTranslation(result.text, for: id)
            if let segmentId {
                recorder?.recordTranslation(
                    segmentId: segmentId, engine: AppSettings.appleTranslationEngine, targetLanguage: result.targetLanguage, text: result.text,
                    latencyMs: requested.duration(to: .now).milliseconds
                )
            }
        }
    }

    private func translateWithLLM(_ llm: LLMTranslationRouter, text: String, lineID id: UUID, segmentId: UUID?) {
        streamingLines.insert(id)
        llm.translate(text) { [weak self] partial in
            guard let self, streamingLines.contains(id) else { return }
            store.setTranslation(partial, for: id)
        } completion: { [weak self] outcome in
            guard let self else { return }
            streamingLines.remove(id)
            switch outcome {
            case let .translated(success):
                store.setTranslation(success.text, for: id)
                if let segmentId {
                    recorder?.recordTranslation(
                        segmentId: segmentId, engine: success.engineID, model: success.model,
                        targetLanguage: success.targetLanguage, text: success.text, latencyMs: success.latencyMs
                    )
                }
            case .fallback:
                // LLM paused, or this request failed (timeout, error, refusal): use Apple translation (the database
                // records the engine actually used). Pauses are shown by `llmTransition`; single failures only logged.
                translateWithApple(text, lineID: id, segmentId: segmentId)
            }
        }
    }

    // MARK: - LLM availability

    private func networkChanged(available: Bool) {
        networkAvailable = available
        llmRouter?.networkChanged(available: available)
    }

    private func llmTransition(_ transition: LLMCircuitBreaker.Transition, profile: LLMProfile) {
        llmResumedNoticeTask?.cancel()
        store.llmResumed = false
        switch transition {
        case let .paused(reason, _):
            store.llmPauseReason = Self.pauseDescription(reason, profile: profile)
        case let .suspended(message):
            store.llmPauseReason = String(localized: "LLM translation stopped — using Apple Translation")
            let error = String(localized: "LLM translation stopped; Apple Translation is used until the LLM service settings change: \(message)")
            llmErrorMessage = error
            store.errorMessage = error
        case .resumed:
            store.llmPauseReason = nil
            store.llmResumed = true
            llmResumedNoticeTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.store.llmResumed = false
            }
        }
    }

    static func pauseDescription(_ reason: LLMCircuitBreaker.PauseReason, profile: LLMProfile) -> String {
        let host = profile.hostDescription
        switch reason {
        case .offline: return String(localized: "No network — LLM paused, using Apple Translation")
        case .timedOut: return String(localized: "\(profile.name) isn’t responding — using Apple Translation")
        case .unreachable: return String(localized: "Can’t reach \(host) — using Apple Translation")
        case .serverError: return String(localized: "\(host) is having problems — using Apple Translation")
        case .rateLimited: return String(localized: "Rate-limited by \(host) — using Apple Translation")
        case .unavailable: return String(localized: "On-device model unavailable — using Apple Translation")
        }
    }

    // MARK: - Settings changes

    func languagesChanged() {
        translator.cancelPartial()
        translator.configure(source: settings.source, target: settings.target)
        configureLLM()
        // The spoken language can change the engine (Apple Speech locale, or the Whisper fallback).
        loadModel()
    }

    /// The translation engine or the LLM service configuration changed.
    func translationEngineChanged() {
        configureLLM()
    }

    /// Creates the LLM translator from the current settings. Falls back to Apple translation if the selected profile does not exist or is misconfigured.
    private func configureLLM() {
        llmRouter = nil
        store.llmProfile = nil
        store.llmPauseReason = nil
        store.llmResumed = false
        llmResumedNoticeTask?.cancel()
        if let llmErrorMessage, store.errorMessage == llmErrorMessage { store.errorMessage = nil }
        llmErrorMessage = nil
        guard let id = settings.translationProfileID, let profileStore else { return }
        do {
            guard let profile = try profileStore.profile(id: id) else {
                settings.translationEngine = AppSettings.appleTranslationEngine
                return
            }
            let provider = try profileStore.provider(for: profile)
            let translator = LLMTranslator(provider: provider, settings: LLMTranslator.Settings(
                engineID: profile.engineID,
                model: profile.effectiveModel,
                targetCode: settings.target.code,
                targetName: LLMTranslator.englishName(for: settings.target.code),
                sourceName: settings.source.recognitionCode.map(LLMTranslator.englishName(for:)),
                maxConcurrency: profile.maxConcurrency,
                // The first request to a local model may need to load the model first, so allow more time.
                timeout: .seconds(profile.isLocal ? 20 : 10),
                glossary: (try? database?.glossary(enabledOnly: true))?
                    .map { LLMTranslator.GlossaryEntry(source: $0.source, target: $0.target) } ?? []
            ))
            let router = LLMTranslationRouter(translator: translator, usesInternet: !profile.isLocal)
            router.onTransition = { [weak self, weak router] transition in
                guard let self, let router, router === llmRouter else { return }
                llmTransition(transition, profile: profile)
            }
            llmRouter = router
            store.llmProfile = profile
            if networkAvailable == false { router.networkChanged(available: false) }
        } catch {
            store.errorMessage = String(localized: "Can’t use LLM translation; using Apple Translation instead: \(error.localizedDescription)")
        }
    }
}
