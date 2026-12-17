import Foundation

/// The composition root: builds the app's long-lived services once, in dependency order, and hands them to whoever
/// needs them. Nothing else creates these objects and none of them is a singleton.
@MainActor
final class AppServices {
    let settings: AppSettings
    /// What the notch shows: subtitle lines, listening state and notices.
    let store: SubtitleStore
    /// Meeting-records database; `nil` if it failed to open (subtitles still work, they just are not saved).
    let database: AppDatabase?
    /// Records sessions, segments and translations; `nil` without a database.
    let recorder: MeetingRecorder?
    /// LLM service profiles; `nil` without a database (only Apple translation is available).
    let catalog: LLMProfileCatalog?
    /// Post-meeting summaries; `nil` without a database.
    let summaries: MeetingSummaryService?
    let translator: AppleTranslator
    /// Apple vs LLM translation of the subtitles.
    let translation: TranslationCoordinator
    /// Whisper models on disk and their downloads.
    let models: ModelManager
    /// Apple speech assets.
    let speechAssets: SpeechAssetManager
    /// Starts and stops listening; runs the audio → text → translation flow.
    let listening: ListeningController

    init(settings: AppSettings? = nil) {
        let settings = settings ?? AppSettings(defaults: AppSettings.launchDefaults)
        self.settings = settings
        let store = SubtitleStore()
        self.store = store

        var database: AppDatabase?
        do {
            let opened = try AppDatabase.openOnDisk()
            try opened.closeUnfinishedSessions()
            database = opened
        } catch {
            store.post(String(localized: "Couldn’t open the meeting records database: \(error.localizedDescription)"), from: .database)
        }
        self.database = database
        let recorder = database.map { MeetingRecorder(database: $0) }
        recorder?.onError = { [weak store] message in
            Task { @MainActor in store?.post(message, from: .recording) }
        }
        self.recorder = recorder
        let catalog = database.map { LLMProfileCatalog(store: LLMProfileStore(database: $0)) }
        self.catalog = catalog
        summaries = database.flatMap { database in
            catalog.map { MeetingSummaryService(database: database, catalog: $0, settings: settings) }
        }

        translator = AppleTranslator()
        translation = TranslationCoordinator(
            settings: settings, store: store, apple: translator, catalog: catalog, database: database, recorder: recorder
        )
        models = ModelManager(
            storage: .standard,
            selectedVariant: { settings.modelVariant },
            endpoint: { ModelHub.endpoint(from: settings.modelEndpoint) }
        )
        speechAssets = SpeechAssetManager()
        listening = ListeningController(
            settings: settings, store: store, translation: translation, recorder: recorder,
            models: models, speechAssets: speechAssets
        )

        // A session that just ended goes to the summary service, which decides whether to summarize it
        // automatically (after the session's LLM translations still streaming have finished).
        let summaries = summaries
        let translation = translation
        listening.onSessionEnded = { sessionId in
            summaries?.sessionEnded(sessionId) { translation.hasStreamingTranslations }
        }
    }

    /// Starts the background work: translation and network monitoring, the target-language list, the engines, and
    /// the reactions to settings changes.
    func start() {
        translation.start()
        Task { [translator] in await translator.loadTargetLanguages() }
        listening.bootstrap()
    }

    /// An install from before the welcome window existed: it has meeting records or a downloaded Whisper model.
    var isExistingInstall: Bool {
        let hasMeetings = (try? database?.hasSessions()) ?? false
        return hasMeetings || models.installed.contains(where: \.isComplete)
    }

    /// Id of the session being recorded (it cannot be deleted from the meeting-records window).
    nonisolated var activeSessionId: UUID? { recorder?.currentSession?.id }
}
