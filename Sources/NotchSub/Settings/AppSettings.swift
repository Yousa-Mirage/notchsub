import Foundation
import Observation
import WhisperKit

/// A language. `code` is a BCP-47 identifier (e.g. "en", "tr", "zh-Hant"); names are displayed in the system language.
struct LanguageOption: Identifiable, Hashable {
    let code: String
    var id: String { code }

    var localeLanguage: Locale.Language { Locale.Language(identifier: code) }
    /// Bare language code for comparing with the code Whisper returns ("zh-Hant" → "zh").
    var baseCode: String { localeLanguage.languageCode?.identifier ?? code }

    var name: String {
        if self == .auto { return String(localized: "Detect automatically") }
        let name = Locale.current.localizedString(forIdentifier: code) ?? code
        return name.prefix(1).uppercased(with: Locale.current) + name.dropFirst()
    }

    var short: String {
        self == .auto ? String(localized: "AUTO") : code.uppercased()
    }

    static let auto = LanguageOption(code: "auto")

    /// The code passed to the recognizer and recorded with a session; `nil` for automatic detection.
    var recognitionCode: String? { self == .auto ? nil : code }

    /// All languages Whisper can recognize (~99), alphabetical in the system language.
    static let spokenLanguages: [LanguageOption] = Constants.languageCodes
        .map { LanguageOption(code: $0) }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

    /// The Mac's primary language (e.g. "tr", "en", "zh-Hans").
    static var system: LanguageOption {
        let language = Locale.Language(identifier: Locale.preferredLanguages.first ?? "en")
        let code = language.languageCode?.identifier ?? "en"
        if code == "zh" {
            return LanguageOption(code: language.script?.identifier == "Hant" ? "zh-Hant" : "zh-Hans")
        }
        return LanguageOption(code: code)
    }
}

/// Whisper model options (folder names in the argmaxinc/whisperkit-coreml repo).
struct ModelOption: Identifiable, Hashable {
    static func find(_ variant: String) -> ModelOption? { all.first { $0.variant == variant } }

    let variant: String
    private let nameResource: LocalizedStringResource
    private let detailResource: LocalizedStringResource
    var id: String { variant }

    var name: String { String(localized: nameResource) }
    var detail: String { String(localized: detailResource) }

    init(variant: String, name: LocalizedStringResource, detail: LocalizedStringResource) {
        self.variant = variant
        nameResource = name
        detailResource = detail
    }

    static func == (lhs: ModelOption, rhs: ModelOption) -> Bool { lhs.variant == rhs.variant }
    func hash(into hasher: inout Hasher) { hasher.combine(variant) }

    static let all: [ModelOption] = [
        .init(variant: "openai_whisper-large-v3-v20240930_turbo_632MB",
              name: "Large v3 Turbo (compressed)",
              detail: "~630 MB · best quality/speed balance (recommended)"),
        .init(variant: "openai_whisper-large-v3-v20240930_turbo",
              name: "Large v3 Turbo (full)",
              detail: "~1.6 GB · highest quality"),
        .init(variant: "openai_whisper-small_216MB",
              name: "Small",
              detail: "~216 MB · fastest, lower quality"),
    ]

    static let `default` = all[0]
}

@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    private let defaults: UserDefaults

    var sourceLanguage: String { didSet { defaults.set(sourceLanguage, forKey: "sourceLanguage") } }
    var targetLanguage: String { didSet { defaults.set(targetLanguage, forKey: "targetLanguage") } }
    var modelVariant: String { didSet { defaults.set(modelVariant, forKey: "modelVariant") } }
    var fontSize: Double { didSet { defaults.set(fontSize, forKey: "fontSize") } }
    var showOriginal: Bool { didSet { defaults.set(showOriginal, forKey: "showOriginal") } }
    /// Don't close the pane when clicking outside while listening.
    var keepOpenWhileListening: Bool { didSet { defaults.set(keepOpenWhileListening, forKey: "keepOpenWhileListening") } }
    /// Which screen the subtitles are shown on.
    var displayMode: DisplayMode { didSet { defaults.set(displayMode.storageValue, forKey: "displayMode") } }
    /// Name of the screen chosen in `fixed` mode. When the screen is disconnected, the UI shows it as "name (not connected)".
    var fixedDisplayName: String { didSet { defaults.set(fixedDisplayName, forKey: "fixedDisplayName") } }
    /// While listening, archive the meeting audio as AAC (about 14 MB/hour) for later playback and re-transcription.
    var archiveAudio: Bool { didSet { defaults.set(archiveAudio, forKey: "archiveAudio") } }
    /// Translation engine for confirmed sentences: `apple`, or the id of an LLM profile.
    var translationEngine: String { didSet { defaults.set(translationEngine, forKey: "translationEngine") } }
    /// Download endpoint for Whisper models (Hugging Face or a mirror, e.g. https://hf-mirror.com); an empty string means the official address.
    var modelEndpoint: String { didSet { defaults.set(modelEndpoint, forKey: Self.modelEndpointKey) } }
    /// Transcribe the microphone as a separate "me" channel while listening. Off by default; needs microphone permission.
    var transcribeMicrophone: Bool { didSet { defaults.set(transcribeMicrophone, forKey: "transcribeMicrophone") } }
    /// Also show the "me" channel in the notch (it is always saved in the meeting records).
    var showMySpeech: Bool { didSet { defaults.set(showMySpeech, forKey: "showMySpeech") } }
    /// Speech recognition engine. Apple Speech falls back to Whisper when the spoken language is automatic or unsupported.
    var transcriptionEngine: TranscriptionEngineKind {
        didSet { defaults.set(transcriptionEngine.rawValue, forKey: "transcriptionEngine") }
    }
    /// LLM profile that writes post-meeting summaries: `automaticSummaryProfile`, `noSummaryProfile`, or a profile id.
    var summaryProfile: String { didSet { defaults.set(summaryProfile, forKey: "summaryProfile") } }
    /// Summarize each meeting in the background when listening stops. Off by default.
    var autoSummarize: Bool { didSet { defaults.set(autoSummarize, forKey: "autoSummarize") } }

    /// - Parameter defaults: where settings are stored; tests pass a scratch suite.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Default: subtitles in the Mac's language. If the system language is English, the source language is detected automatically.
        let system = LanguageOption.system
        defaults.register(defaults: [
            "sourceLanguage": system.baseCode == "en" ? LanguageOption.auto.code : "en",
            "targetLanguage": system.code,
            "modelVariant": ModelOption.default.variant,
            "fontSize": 17.0,
            "showOriginal": true,
            "keepOpenWhileListening": true,
            "displayMode": DisplayMode.auto.storageValue,
            "fixedDisplayName": "",
            "archiveAudio": true,
            "translationEngine": AppSettings.appleTranslationEngine,
            "transcribeMicrophone": false,
            "showMySpeech": false,
            "summaryProfile": AppSettings.automaticSummaryProfile,
            "autoSummarize": false,
        ])
        sourceLanguage = defaults.string(forKey: "sourceLanguage")!
        targetLanguage = defaults.string(forKey: "targetLanguage")!
        modelVariant = defaults.string(forKey: "modelVariant")!
        fontSize = defaults.double(forKey: "fontSize")
        showOriginal = defaults.bool(forKey: "showOriginal")
        keepOpenWhileListening = defaults.bool(forKey: "keepOpenWhileListening")
        displayMode = DisplayMode(storageValue: defaults.string(forKey: "displayMode"))
        fixedDisplayName = defaults.string(forKey: "fixedDisplayName") ?? ""
        archiveAudio = defaults.bool(forKey: "archiveAudio")
        translationEngine = defaults.string(forKey: "translationEngine") ?? AppSettings.appleTranslationEngine
        modelEndpoint = defaults.string(forKey: Self.modelEndpointKey) ?? ""
        transcribeMicrophone = defaults.bool(forKey: "transcribeMicrophone")
        showMySpeech = defaults.bool(forKey: "showMySpeech")
        transcriptionEngine = defaults.string(forKey: "transcriptionEngine").flatMap(TranscriptionEngineKind.init) ?? .default
        summaryProfile = defaults.string(forKey: "summaryProfile") ?? AppSettings.automaticSummaryProfile
        autoSummarize = defaults.bool(forKey: "autoSummarize")
    }

    static let appleTranslationEngine = "apple"
    nonisolated static let modelEndpointKey = "modelEndpoint"
    /// `summaryProfile` values: follow the translation profile (else the first one), or no summaries.
    nonisolated static let automaticSummaryProfile = ""
    nonisolated static let noSummaryProfile = "none"

    /// Id of the selected LLM profile; `nil` when using Apple translation.
    var translationProfileID: UUID? { UUID(uuidString: translationEngine) }

    var source: LanguageOption { LanguageOption(code: sourceLanguage) }
    var target: LanguageOption { LanguageOption(code: targetLanguage) }
}
