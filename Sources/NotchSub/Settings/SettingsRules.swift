import Foundation

/// What the Settings window shows, and why an option doesn't apply. Kept free of SwiftUI so it can be tested.
enum SettingsRules {
    /// Whether Apple Speech can transcribe `source`, from the speech-asset state of `stateLanguageCode`:
    /// `false` for "Detect automatically" or a language Apple Speech doesn't have, `nil` while that is being checked.
    static func appleSpeechSupport(
        source: LanguageOption, stateLanguageCode: String?, locale: Locale?, status: SpeechAssets.Status?
    ) -> Bool? {
        if source == .auto { return false }
        guard stateLanguageCode == source.recognitionCode else { return nil }
        guard locale != nil else { return false }
        guard let status else { return nil }
        return status != .unsupported
    }

    /// Why the Whisper model doesn't matter right now, or `nil` when Whisper transcribes (or may, as the fallback).
    static func whisperModelUnusedReason(
        engine: TranscriptionEngineKind, appleSpeechSupported: Bool?, source: LanguageOption
    ) -> String? {
        guard engine == .speech, appleSpeechSupported == true else { return nil }
        return String(localized: "Not used: Apple Speech recognizes \(source.name).")
    }

    /// The speech engine's state in plain words.
    static func engineStatus(_ state: EngineState) -> String {
        switch state {
        case .idle: String(localized: "Not loaded (loads when subtitles start)")
        case let .downloading(progress): String(localized: "Downloading \(Int(progress * 100))%")
        case .loading: String(localized: "Preparing…")
        case .ready: String(localized: "Ready ✓")
        case let .failed(message): String(localized: "Error: \(message)")
        }
    }

    /// Why the glossary can't be edited, or `nil`.
    static func glossaryUnavailableReason(translation: TranslationEngineChoice, hasDatabase: Bool) -> String? {
        if !hasDatabase { return databaseUnavailableReason }
        if translation == .apple { return String(localized: "Glossaries apply to AI translation only.") }
        return nil
    }

    /// Shown instead of AI options when the meeting records database (which holds the AI services) can't be opened.
    static var databaseUnavailableReason: String {
        String(localized: "Unavailable: the meeting records database couldn’t be opened.")
    }

    /// The label of the "automatic" summary choice: the translation's AI service when translation uses one, else
    /// the first service (see `LLMProfileResolver.summaryProfile`).
    static func automaticSummaryLabel(translation: TranslationEngineChoice, profiles: [LLMProfile]) -> String {
        if let profile = LLMProfileResolver.translationProfile(translation, in: profiles) {
            return String(localized: "Same as translation (\(profile.name))")
        }
        if let first = profiles.first {
            return String(localized: "Automatic (\(first.name))")
        }
        return String(localized: "Automatic")
    }
}
