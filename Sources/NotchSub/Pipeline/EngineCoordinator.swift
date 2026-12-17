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
    /// The user wants to listen, but the engine needs a download first (nothing is downloaded without a click).
    func engineUnavailable(_ problem: EngineUnavailable)
}

/// Chooses, loads and switches the transcription engine for the current settings (engine, spoken language, Whisper
/// model), and makes the microphone channel's engine. Whisper is used only when it is selected or Apple Speech
/// can't handle the spoken language. Reports progress in `store.engineState` and `store.transcriptionFallback`.
///
/// The engine is planned at launch and whenever the settings change, but loaded only when the user wants to listen
/// (`prepare()`): nothing loads at launch, and nothing is ever downloaded here. A missing Whisper model or Apple
/// speech asset is reported (`engineUnavailable`); the user downloads it in the welcome window or Manage Models.
/// While not listening, a settings change unloads the old engine instead of loading the new one, and
/// `unloadIdleEngine()` frees Whisper after a long idle stretch.
@MainActor
final class EngineCoordinator {
    weak var delegate: EngineCoordinatorDelegate?
    /// The ready engine for `loadedPlan`; `nil` while it is being prepared, if that failed, or when unloaded.
    private(set) var transcriber: (any TranscriptionEngine)?

    private let settings: AppSettings
    private let store: SubtitleStore
    /// The system channel's buffer, which the engine transcribes.
    private let buffer: SampleBuffer
    private let engines: TranscriptionEngineFactory
    private let models: ModelManager
    /// The plan for the current settings; `nil` while it is being worked out.
    private var plan: TranscriptionPlan?
    /// The plan of the engine in `transcriber` or being prepared by `loadTask`.
    private var loadedPlan: TranscriptionPlan?
    private var planTask: Task<Void, Never>?
    /// Prepares the engine for `loadedPlan`; `nil` when done.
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
        // A model downloaded meanwhile (welcome window, Manage Models) lets an engine that failed while the user
        // waits to listen try again.
        models.onDownloadFinished = { [weak self] variant in
            guard variant == settings.modelVariant else { return }
            self?.retryWhileWaiting()
        }
        speechAssets.onInstalled = { [weak self] in self?.retryWhileWaiting() }
    }

    /// Works out the engine for the current settings. While listening a different engine is loaded right away;
    /// otherwise the old one is unloaded and the new one loads at the next `prepare()`.
    func reload() {
        planTask?.cancel()
        plan = nil
        let request = TranscriptionEngineFactory.Request(settings: settings)
        let engines = engines
        planTask = Task { [weak self] in
            let plan = await engines.plan(for: request)
            let microphoneLocale = await engines.microphoneLocale(systemPlan: plan, language: request.language)
            guard let self, !Task.isCancelled else { return }
            self.microphoneLocale = microphoneLocale
            apply(plan)
        }
    }

    /// The user wants to listen: loads the engine unless it is ready or loading. The capture starts when it is
    /// ready (`engineDidBecomeReady`).
    func prepare() {
        guard transcriber == nil, loadTask == nil else { return }
        // Still planning: `apply` loads it, since the user wants to listen.
        guard let plan else { return }
        switchEngine(to: plan)
    }

    /// Frees the Whisper model after a long idle stretch; it loads again at the next `prepare()`. Apple Speech runs
    /// in a system process and costs NotchSub little, so it stays.
    func unloadIdleEngine() {
        guard !store.wantsListening, case .whisper = loadedPlan else { return }
        unload()
    }

    /// The microphone channel's engine: Apple Speech when available, so two Whisper pipelines don't compete for the
    /// Neural Engine; otherwise it shares the system channel's Whisper model and `WhisperEngine` serializes the two pipelines.
    func makeMicrophoneEngine(buffer: SampleBuffer) -> any TranscriptionEngine {
        engines.makeMicrophoneEngine(locale: microphoneLocale, buffer: buffer)
    }

    private func apply(_ plan: TranscriptionPlan) {
        self.plan = plan
        store.transcriptionFallback = plan.fallback
        if plan == loadedPlan, transcriber != nil || loadTask != nil {
            // Same engine (ready or being prepared); only the language passed to it may have changed.
            if transcriber != nil, store.isCapturing {
                delegate?.engineLanguageMayHaveChanged()
            }
            return
        }
        if store.wantsListening {
            switchEngine(to: plan)
        } else {
            unload()
        }
    }

    private func retryWhileWaiting() {
        guard store.wantsListening else { return }
        prepare()
    }

    /// Drops the engine (and the Whisper model's memory) without loading another one.
    private func unload() {
        loadTask?.cancel()
        loadTask = nil
        transcriber = nil
        loadedPlan = nil
        engines.whisper.unload()
        setEngineState(.idle)
    }

    private func switchEngine(to plan: TranscriptionPlan) {
        delegate?.engineWillSwitch()
        loadTask?.cancel()
        transcriber = nil
        loadedPlan = plan
        setEngineState(.loading)
        let engines = engines
        let buffer = buffer
        let endpoint = ModelHub.endpoint(from: settings.modelEndpoint)
        loadTask = Task { [weak self] in
            let result: Result<any TranscriptionEngine, Error>
            do {
                result = .success(try await engines.makeEngine(
                    for: plan, buffer: buffer, endpoint: endpoint, allowDownload: false
                ) { state in
                    Task { @MainActor in
                        guard let self, self.transcriber == nil, self.loadTask != nil else { return }
                        self.setEngineState(state)
                    }
                })
            } catch {
                result = .failure(error)
            }
            // A newer plan replaced this one, or the engine was unloaded.
            guard let self, !Task.isCancelled else { return }
            loadTask = nil
            switch result {
            case let .success(engine):
                transcriber = engine
                setEngineState(.ready)
                if store.wantsListening { delegate?.engineDidBecomeReady() }
            case let .failure(error as EngineUnavailable):
                loadedPlan = nil
                setEngineState(.idle)
                delegate?.engineUnavailable(error)
            case let .failure(error):
                loadedPlan = nil
                setEngineState(.failed(error.localizedDescription))
            }
        }
    }

    private func setEngineState(_ state: EngineState) {
        guard store.engineState != state else { return }
        store.engineState = state
        // After loading, rescan so the model picker can show the size of the model in use.
        if case .downloading = state { return }
        models.refresh()
    }
}
