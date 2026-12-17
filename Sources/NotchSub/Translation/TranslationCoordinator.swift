import Foundation

/// What `TranslationCoordinator` needs from Apple Translation (`AppleTranslator`; a fake in tests).
@MainActor
protocol AppleTranslating: AnyObject {
    func configure(source: LanguageOption, target: LanguageOption)
    func needsTranslation(detectedLanguage: String?) -> Bool
    func differsFromTarget(detectedLanguage: String?) -> Bool
    func translate(_ text: String, completion: @escaping (AppleTranslator.Result?) -> Void)
    func translatePartial(_ text: String, completion: @escaping (String?) -> Void)
    func cancelPartial()
}

extension AppleTranslator: AppleTranslating {}

/// What `TranslationCoordinator` needs from the LLM translation (`LLMTranslationRouter`; a fake in tests).
@MainActor
protocol LLMRouting: AnyObject {
    var onTransition: ((LLMCircuitBreaker.Transition) -> Void)? { get set }
    func translate(
        _ text: String,
        onPartial: @escaping @MainActor (String) -> Void,
        completion: @escaping @MainActor (LLMTranslationRouter.Outcome) -> Void
    )
    func networkChanged(available: Bool)
}

extension LLMTranslationRouter: LLMRouting {}

/// Translates the subtitles. Confirmed sentences go to the LLM profile chosen in Settings, falling back to Apple
/// Translation sentence by sentence when it fails or is paused (see `LLMTranslationRouter`); partial text and
/// everything else go to Apple Translation. Shows the LLM's status in the notch, tells the router about the network,
/// and records every translation with the engine that actually produced it.
@MainActor
final class TranslationCoordinator {
    /// Creates the LLM translation for a profile; tests replace it with a fake.
    typealias RouterFactory = @MainActor (LLMProfile) throws -> any LLMRouting

    private let settings: AppSettings
    private let store: SubtitleStore
    private let apple: any AppleTranslating
    private let catalog: LLMProfileCatalog?
    private let database: AppDatabase?
    private let recorder: MeetingRecorder?
    private let routerFactory: RouterFactory?
    /// LLM translation for the current profile; pauses itself (falling back to Apple Translation) when the service fails.
    private var llmRouter: (any LLMRouting)?
    /// Subtitle lines currently being translated by the LLM via streaming; removed once done, so late streaming chunks never overwrite the final translation.
    private var streamingLines: Set<UUID> = []
    private var llmResumedNoticeTask: Task<Void, Never>?
    private let network = NetworkPathMonitor()
    /// Last reported network path state; `nil` until the monitor reports.
    private var networkAvailable: Bool?
    /// The languages Apple Translation was last configured with.
    private var configuredLanguages: [String]?

    /// - Parameter makeRouter: creates the LLM translation for a profile; `nil` for the real one.
    init(
        settings: AppSettings,
        store: SubtitleStore,
        apple: any AppleTranslating,
        catalog: LLMProfileCatalog?,
        database: AppDatabase?,
        recorder: MeetingRecorder?,
        makeRouter: RouterFactory? = nil
    ) {
        self.settings = settings
        self.store = store
        self.apple = apple
        self.catalog = catalog
        self.database = database
        self.recorder = recorder
        routerFactory = makeRouter
    }

    /// Configures the translation for the current settings and starts watching the network.
    func start() {
        reconfigure()
        network.start { [weak self] available in
            Task { @MainActor in self?.networkChanged(available: available) }
        }
    }

    /// Whether LLM translations of confirmed sentences are still streaming in.
    var hasStreamingTranslations: Bool { !streamingLines.isEmpty }

    // MARK: - Translating

    /// Whether partial text in `detectedLanguage` is translated (always by Apple Translation).
    func partialNeedsTranslation(detectedLanguage: String?) -> Bool {
        apple.needsTranslation(detectedLanguage: detectedLanguage)
    }

    /// Whether a confirmed sentence in `detectedLanguage` is translated. With an LLM, only the language decides
    /// (whether the Apple language pack is installed doesn't matter).
    func lineNeedsTranslation(detectedLanguage: String?) -> Bool {
        llmRouter != nil
            ? apple.differsFromTarget(detectedLanguage: detectedLanguage)
            : apple.needsTranslation(detectedLanguage: detectedLanguage)
    }

    /// Translates partial text with Apple Translation (only the most recent request is translated).
    func translatePartial(_ text: String, completion: @escaping (String?) -> Void) {
        apple.translatePartial(text, completion: completion)
    }

    /// Translates a confirmed sentence shown as subtitle line `lineID` and records it for `segmentId`.
    func translate(_ text: String, lineID: UUID, segmentId: UUID?) {
        if let llmRouter {
            translateWithLLM(llmRouter, text: text, lineID: lineID, segmentId: segmentId)
        } else {
            translateWithApple(text, lineID: lineID, segmentId: segmentId)
        }
    }

    private func translateWithApple(_ text: String, lineID id: UUID, segmentId: UUID?) {
        let recorder = recorder
        let requested = ContinuousClock.now
        apple.translate(text) { [weak store] result in
            guard let result else { return }
            store?.setTranslation(result.text, for: id)
            if let segmentId {
                recorder?.recordTranslation(
                    segmentId: segmentId, engine: AppleTranslator.engineID, targetLanguage: result.targetLanguage, text: result.text,
                    latencyMs: requested.duration(to: .now).milliseconds
                )
            }
        }
    }

    private func translateWithLLM(_ llm: any LLMRouting, text: String, lineID id: UUID, segmentId: UUID?) {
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
                // records the engine actually used). Pauses are shown by `llmTransition`; single failures are only logged.
                translateWithApple(text, lineID: id, segmentId: segmentId)
            }
        }
    }

    // MARK: - LLM availability

    func networkChanged(available: Bool) {
        networkAvailable = available
        llmRouter?.networkChanged(available: available)
    }

    private func llmTransition(_ transition: LLMCircuitBreaker.Transition, profile: LLMProfile) {
        llmResumedNoticeTask?.cancel()
        switch transition {
        case let .paused(reason, _):
            store.llmTranslation = .paused(profile, reason)
        case let .suspended(message):
            store.llmTranslation = .suspended(profile)
            store.post(
                String(localized: "LLM translation stopped; Apple Translation is used until the LLM service settings change: \(message)"),
                from: .llmConfiguration
            )
        case .resumed:
            store.llmTranslation = .resumed(profile)
            llmResumedNoticeTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self, case let .resumed(profile) = store.llmTranslation else { return }
                store.llmTranslation = .active(profile)
            }
        }
    }

    // MARK: - Configuration

    /// Applies the current settings: the languages (to Apple Translation, dropping a pending partial translation
    /// when they changed) and the LLM translation, which is created anew from the selected profile. Falls back to
    /// Apple translation if the selected profile does not exist or is misconfigured. Also called when the LLM
    /// profiles or the glossary change.
    func reconfigure() {
        let languages = [settings.sourceLanguage, settings.targetLanguage]
        if languages != configuredLanguages {
            if configuredLanguages != nil { apple.cancelPartial() }
            apple.configure(source: settings.source, target: settings.target)
            configuredLanguages = languages
        }
        configureLLM()
    }

    private func configureLLM() {
        llmRouter = nil
        store.llmTranslation = .off
        llmResumedNoticeTask?.cancel()
        store.clear(.llmConfiguration)
        guard settings.translationEngine != .apple, let catalog else { return }
        do {
            guard let profile = LLMProfileResolver.translationProfile(settings.translationEngine, in: catalog.profiles) else {
                settings.translationEngine = .apple
                return
            }
            let router = try routerFactory?(profile) ?? makeRouter(for: profile, store: catalog.store)
            router.onTransition = { [weak self, weak router] transition in
                guard let self, let router, router === llmRouter else { return }
                llmTransition(transition, profile: profile)
            }
            llmRouter = router
            store.llmTranslation = .active(profile)
            if networkAvailable == false { router.networkChanged(available: false) }
        } catch {
            store.post(
                String(localized: "Can’t use LLM translation; using Apple Translation instead: \(error.localizedDescription)"),
                from: .llmConfiguration
            )
        }
    }

    private func makeRouter(for profile: LLMProfile, store profiles: LLMProfileStore) throws -> any LLMRouting {
        let provider = try profiles.provider(for: profile)
        let translator = LLMTranslator(provider: provider, configuration: LLMTranslator.Configuration(
            engineID: profile.engineID,
            model: profile.effectiveModel,
            targetCode: settings.target.code,
            targetName: settings.target.promptName,
            sourceName: settings.source.recognitionCode.map { LanguageOption(code: $0).promptName },
            maxConcurrency: profile.maxConcurrency,
            // The first request to a local model may need to load the model first, so allow more time.
            timeout: .seconds(profile.isLocal ? 20 : 10),
            glossary: (try? database?.glossary(enabledOnly: true))?
                .map { LLMTranslator.GlossaryEntry(source: $0.source, target: $0.target) } ?? []
        ))
        return LLMTranslationRouter(translator: translator, usesInternet: !profile.isLocal)
    }
}
