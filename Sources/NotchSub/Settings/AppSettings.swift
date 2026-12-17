import Foundation
import Observation

/// The `UserDefaults` keys of the settings. The app reads them through `AppSettings`; the command-line tools,
/// which don't run on the main actor, through `AppSettings.snapshot()`.
enum SettingsKey {
    static let sourceLanguage = "sourceLanguage"
    static let targetLanguage = "targetLanguage"
    static let modelVariant = "modelVariant"
    static let fontSize = "fontSize"
    static let showOriginal = "showOriginal"
    static let keepOpenWhileListening = "keepOpenWhileListening"
    static let displayMode = "displayMode"
    static let fixedDisplayName = "fixedDisplayName"
    static let archiveAudio = "archiveAudio"
    static let translationEngine = "translationEngine"
    static let modelEndpoint = "modelEndpoint"
    static let transcribeMicrophone = "transcribeMicrophone"
    static let showMySpeech = "showMySpeech"
    static let transcriptionEngine = "transcriptionEngine"
    static let summaryProfile = "summaryProfile"
    static let autoSummarize = "autoSummarize"
    static let setupCompleted = "setupCompleted"
}

@MainActor
@Observable
final class AppSettings {
    private let defaults: UserDefaults

    var sourceLanguage: String { didSet { defaults.set(sourceLanguage, forKey: SettingsKey.sourceLanguage) } }
    var targetLanguage: String { didSet { defaults.set(targetLanguage, forKey: SettingsKey.targetLanguage) } }
    var modelVariant: String { didSet { defaults.set(modelVariant, forKey: SettingsKey.modelVariant) } }
    var fontSize: Double { didSet { defaults.set(fontSize, forKey: SettingsKey.fontSize) } }
    var showOriginal: Bool { didSet { defaults.set(showOriginal, forKey: SettingsKey.showOriginal) } }
    /// While listening, keep the pane open when clicking outside it (e.g. into the meeting app). Hiding the pane
    /// never stops listening; this only decides whether the subtitles stay in view.
    var keepOpenWhileListening: Bool { didSet { defaults.set(keepOpenWhileListening, forKey: SettingsKey.keepOpenWhileListening) } }
    /// Which screen the subtitles are shown on.
    var displayMode: DisplayMode { didSet { defaults.set(displayMode.storageValue, forKey: SettingsKey.displayMode) } }
    /// Name of the screen chosen in `fixed` mode. When the screen is disconnected, the UI shows it as "name (not connected)".
    var fixedDisplayName: String { didSet { defaults.set(fixedDisplayName, forKey: SettingsKey.fixedDisplayName) } }
    /// While listening, archive the meeting audio as AAC (about 14 MB/hour) for later playback and re-transcription.
    var archiveAudio: Bool { didSet { defaults.set(archiveAudio, forKey: SettingsKey.archiveAudio) } }
    /// Translation engine for confirmed sentences: Apple Translation, or an LLM profile.
    var translationEngine: TranslationEngineChoice {
        didSet { defaults.set(translationEngine.storageValue, forKey: SettingsKey.translationEngine) }
    }
    /// Download endpoint for Whisper models (Hugging Face or a mirror, e.g. https://hf-mirror.com); an empty string means the official address.
    var modelEndpoint: String { didSet { defaults.set(modelEndpoint, forKey: SettingsKey.modelEndpoint) } }
    /// Transcribe the microphone as a separate "me" channel while listening. Off by default; needs microphone permission.
    var transcribeMicrophone: Bool { didSet { defaults.set(transcribeMicrophone, forKey: SettingsKey.transcribeMicrophone) } }
    /// Also show the "me" channel in the notch (it is always saved in the meeting records).
    var showMySpeech: Bool { didSet { defaults.set(showMySpeech, forKey: SettingsKey.showMySpeech) } }
    /// Speech recognition engine. Apple Speech falls back to Whisper when the spoken language is automatic or unsupported.
    var transcriptionEngine: TranscriptionEngineKind {
        didSet { defaults.set(transcriptionEngine.rawValue, forKey: SettingsKey.transcriptionEngine) }
    }
    /// LLM profile that writes post-meeting summaries.
    var summaryProfile: SummaryProfileChoice {
        didSet { defaults.set(summaryProfile.storageValue, forKey: SettingsKey.summaryProfile) }
    }
    /// Summarize each meeting in the background when listening stops. Off by default.
    var autoSummarize: Bool { didSet { defaults.set(autoSummarize, forKey: SettingsKey.autoSummarize) } }
    /// The welcome window was finished (or the install predates it); until then it opens at launch.
    var setupCompleted: Bool { didSet { defaults.set(setupCompleted, forKey: SettingsKey.setupCompleted) } }

    /// - Parameter defaults: where settings are stored; tests pass a scratch suite.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Default: subtitles in the Mac's language. If the system language is English, the source language is detected automatically.
        let system = LanguageOption.system
        defaults.register(defaults: [
            SettingsKey.sourceLanguage: system.baseCode == "en" ? LanguageOption.auto.code : "en",
            SettingsKey.targetLanguage: system.code,
            SettingsKey.modelVariant: ModelOption.default.variant,
            SettingsKey.fontSize: 17.0,
            SettingsKey.showOriginal: true,
            SettingsKey.keepOpenWhileListening: true,
            SettingsKey.displayMode: DisplayMode.auto.storageValue,
            SettingsKey.fixedDisplayName: "",
            SettingsKey.archiveAudio: true,
            SettingsKey.translationEngine: TranslationEngineChoice.apple.storageValue,
            SettingsKey.transcribeMicrophone: false,
            SettingsKey.showMySpeech: false,
            SettingsKey.summaryProfile: SummaryProfileChoice.automatic.storageValue,
            SettingsKey.autoSummarize: false,
            SettingsKey.setupCompleted: false,
        ])
        sourceLanguage = defaults.string(forKey: SettingsKey.sourceLanguage)!
        targetLanguage = defaults.string(forKey: SettingsKey.targetLanguage)!
        modelVariant = defaults.string(forKey: SettingsKey.modelVariant)!
        fontSize = defaults.double(forKey: SettingsKey.fontSize)
        showOriginal = defaults.bool(forKey: SettingsKey.showOriginal)
        keepOpenWhileListening = defaults.bool(forKey: SettingsKey.keepOpenWhileListening)
        displayMode = DisplayMode(storageValue: defaults.string(forKey: SettingsKey.displayMode))
        fixedDisplayName = defaults.string(forKey: SettingsKey.fixedDisplayName) ?? ""
        archiveAudio = defaults.bool(forKey: SettingsKey.archiveAudio)
        translationEngine = TranslationEngineChoice(storageValue: defaults.string(forKey: SettingsKey.translationEngine))
        modelEndpoint = defaults.string(forKey: SettingsKey.modelEndpoint) ?? ""
        transcribeMicrophone = defaults.bool(forKey: SettingsKey.transcribeMicrophone)
        showMySpeech = defaults.bool(forKey: SettingsKey.showMySpeech)
        transcriptionEngine = defaults.string(forKey: SettingsKey.transcriptionEngine).flatMap(TranscriptionEngineKind.init) ?? .default
        summaryProfile = SummaryProfileChoice(storageValue: defaults.string(forKey: SettingsKey.summaryProfile))
        autoSummarize = defaults.bool(forKey: SettingsKey.autoSummarize)
        setupCompleted = defaults.bool(forKey: SettingsKey.setupCompleted)
    }

    /// Where the app keeps its settings: normally the standard defaults. During development the
    /// `NOTCHSUB_DEFAULTS_SUITE` environment variable names a separate defaults domain instead (like
    /// `NOTCHSUB_DATA_DIR` for the meeting records), so a first launch can be tried without touching the real settings.
    nonisolated static var launchDefaults: UserDefaults {
        if let suite = ProcessInfo.processInfo.environment["NOTCHSUB_DEFAULTS_SUITE"], !suite.isEmpty,
           let defaults = UserDefaults(suiteName: suite) {
            return defaults
        }
        return .standard
    }

    var source: LanguageOption { LanguageOption(code: sourceLanguage) }
    var target: LanguageOption { LanguageOption(code: targetLanguage) }
}

extension AppSettings {
    /// The settings the command-line tools (`--selftest`, `--summarize`) share with the app.
    struct Snapshot: Sendable {
        /// `nil` when it was never set (the app's default, the system language, is registered only by `AppSettings`).
        var targetLanguage: String?
        var modelEndpoint: String
        var translationEngine: TranslationEngineChoice
        var summaryProfile: SummaryProfileChoice
    }

    /// Reads the settings without the main actor (and without registering the defaults).
    nonisolated static func snapshot(_ defaults: UserDefaults = .standard) -> Snapshot {
        Snapshot(
            targetLanguage: defaults.string(forKey: SettingsKey.targetLanguage),
            modelEndpoint: defaults.string(forKey: SettingsKey.modelEndpoint) ?? "",
            translationEngine: TranslationEngineChoice(storageValue: defaults.string(forKey: SettingsKey.translationEngine)),
            summaryProfile: SummaryProfileChoice(storageValue: defaults.string(forKey: SettingsKey.summaryProfile))
        )
    }
}
