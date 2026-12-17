import Foundation

/// What `EngineCoordinator` asks of the listening pipeline when the engine changes.
@MainActor
protocol EngineCoordinatorDelegate: AnyObject {
    /// The engine is about to be replaced: stop the capture (listening resumes once the new engine is ready).
    func engineWillSwitch()
    /// A new engine is ready and the user wants to listen: start the capture.
    func engineDidBecomeReady()
    /// The same engine stays while capturing, but the spoken language passed to it may have changed: restart the
    /// transcription of both channels.
    func engineLanguageMayHaveChanged()
}

/// Chooses, loads and switches the transcription engine for the current settings (engine, spoken language, Whisper
/// model), and makes the microphone channel's engine. Whisper is loaded only when it is selected or Apple Speech
/// can't handle the spoken language. Reports progress in `store.engineState` and `store.transcriptionFallback`.
///
/// Also reacts to models becoming available: a Whisper model or Apple speech asset downloaded in "Manage Models"
/// reloads an engine that failed (e.g. offline), and the model list is rescanned when the engine has downloaded a
/// model itself.
@MainActor
final class EngineCoordinator {
    weak var delegate: EngineCoordinatorDelegate?
    /// The engine for `transcriptionPlan`; `nil` while it is being prepared or if that failed.
    private(set) var transcriber: (any TranscriptionEngine)?

    private let settings: AppSettings
    private let store: SubtitleStore
    /// The system channel's buffer, which the engine transcribes.
    private let buffer: SampleBuffer
    private let engines: TranscriptionEngineFactory
    private let models: ModelManager
    private var transcriptionPlan: TranscriptionPlan?
    private var planTask: Task<Void, Never>?
    /// Prepares the engine for `transcriptionPlan`; `nil` when done.
    private var loadTask: Task<Void, Never>?
    /// Apple Speech locale for the microphone channel (`nil`: share Whisper); set with the system plan in `reload()`.
    private var microphoneLocale: Locale?

    init(
        settings: AppSettings,
        store: SubtitleStore,
        buffer: SampleBuffer,
        models: ModelManager,
        speechAssets: SpeechAssetManager,
        engines: TranscriptionEngineFactory = TranscriptionEngineFactory()
    ) {
        self.settings = settings
        self.store = store
        self.buffer = buffer
        self.models = models
        self.engines = engines
        models.onDownloadFinished = { [weak self] variant in
            guard let self, variant == settings.modelVariant else { return }
            switch store.engineState {
            case .failed, .idle: reload()
            default: break
            }
        }
        speechAssets.onInstalled = { [weak self] in
            guard let self, case .failed = store.engineState else { return }
            reload()
        }
    }

    /// Prepares the transcription engine for the current settings.
    func reload() {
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
                    delegate?.engineLanguageMayHaveChanged()
                }
                return
            }
            switchEngine(to: plan)
        }
    }

    /// The microphone channel's engine: Apple Speech when available, so two Whisper pipelines don't compete for the
    /// Neural Engine; otherwise it shares the system channel's Whisper model and `WhisperEngine` serializes the two pipelines.
    func makeMicrophoneEngine(buffer: SampleBuffer) -> any TranscriptionEngine {
        engines.makeMicrophoneEngine(locale: microphoneLocale, buffer: buffer)
    }

    private func switchEngine(to plan: TranscriptionPlan) {
        delegate?.engineWillSwitch()
        loadTask?.cancel()
        transcriber = nil
        transcriptionPlan = plan
        setEngineState(.loading)
        let engines = engines
        let buffer = buffer
        let endpoint = ModelHub.endpoint(from: settings.modelEndpoint)
        loadTask = Task { [weak self] in
            let result: Result<any TranscriptionEngine, Error>
            do {
                result = .success(try await engines.makeEngine(for: plan, buffer: buffer, endpoint: endpoint) { state in
                    Task { @MainActor in
                        guard let self, self.transcriber == nil else { return }
                        self.setEngineState(state)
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
                setEngineState(.ready)
                if store.wantsListening { delegate?.engineDidBecomeReady() }
            case let .failure(error):
                setEngineState(.failed(error.localizedDescription))
            }
        }
    }

    private func setEngineState(_ state: EngineState) {
        guard store.engineState != state else { return }
        store.engineState = state
        // After the engine finished downloading the current model itself, rescan so the model picker can show its
        // size (not scanned while downloading).
        if case .downloading = state { return }
        models.refresh()
    }
}
