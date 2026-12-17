import Foundation
import Testing
@testable import NotchSub

@Suite struct SettingsRulesTests {
    private let english = LanguageOption(code: "en")

    @Test func appleSpeechSupportFollowsTheAssetStateOfTheCurrentLanguage() {
        let locale = Locale(identifier: "en-US")
        // "Detect automatically" can't use Apple Speech.
        #expect(SettingsRules.appleSpeechSupport(source: .auto, stateLanguageCode: nil, locale: nil, status: nil) == false)
        // The state belongs to another language: still checking.
        #expect(SettingsRules.appleSpeechSupport(source: english, stateLanguageCode: "fr", locale: locale, status: .installed) == nil)
        // No locale for the language: unsupported.
        #expect(SettingsRules.appleSpeechSupport(source: english, stateLanguageCode: "en", locale: nil, status: nil) == false)
        // A locale but no status yet: still checking.
        #expect(SettingsRules.appleSpeechSupport(source: english, stateLanguageCode: "en", locale: locale, status: nil) == nil)
        #expect(SettingsRules.appleSpeechSupport(source: english, stateLanguageCode: "en", locale: locale, status: .unsupported) == false)
        #expect(SettingsRules.appleSpeechSupport(source: english, stateLanguageCode: "en", locale: locale, status: .notInstalled(onDevice: false)) == true)
        #expect(SettingsRules.appleSpeechSupport(source: english, stateLanguageCode: "en", locale: locale, status: .installed) == true)
    }

    @Test func theWhisperModelIsUnusedOnlyWhileAppleSpeechTranscribes() {
        #expect(SettingsRules.whisperModelUnusedReason(engine: .whisper, appleSpeechSupported: true, source: english) == nil)
        // Apple Speech falls back to Whisper for unsupported languages, so the model still matters.
        #expect(SettingsRules.whisperModelUnusedReason(engine: .speech, appleSpeechSupported: false, source: english) == nil)
        #expect(SettingsRules.whisperModelUnusedReason(engine: .speech, appleSpeechSupported: nil, source: english) == nil)
        let reason = SettingsRules.whisperModelUnusedReason(engine: .speech, appleSpeechSupported: true, source: english)
        #expect(reason?.contains(english.name) == true)
    }

    @Test func theGlossaryNeedsAnAIServiceAndTheDatabase() {
        let profile = UUID()
        #expect(SettingsRules.glossaryUnavailableReason(translation: .llm(profile), hasDatabase: true) == nil)
        #expect(SettingsRules.glossaryUnavailableReason(translation: .apple, hasDatabase: true) == "Glossaries apply to AI translation only.")
        #expect(SettingsRules.glossaryUnavailableReason(translation: .llm(profile), hasDatabase: false) == SettingsRules.databaseUnavailableReason)
    }

    @Test func engineStatusIsPlain() {
        #expect(SettingsRules.engineStatus(.idle) == "Not loaded (loads when subtitles start)")
        #expect(SettingsRules.engineStatus(.downloading(0.42)) == "Downloading 42%")
        #expect(SettingsRules.engineStatus(.ready) == "Ready ✓")
        #expect(SettingsRules.engineStatus(.failed("boom")) == "Error: boom")
    }

    @Test func automaticSummaryNamesTheServiceItUses() {
        var ollama = LLMPreset.all.first { $0.id == "ollama" }!.makeProfile()
        ollama.name = "Ollama"
        var cloud = LLMPreset.all.first { $0.id == "openai" }!.makeProfile()
        cloud.name = "OpenAI"
        let profiles = [ollama, cloud]
        #expect(SettingsRules.automaticSummaryLabel(translation: .apple, profiles: []) == "Automatic")
        // Apple Translation: the first service.
        #expect(SettingsRules.automaticSummaryLabel(translation: .apple, profiles: profiles) == "Automatic (Ollama)")
        // AI translation: the same service.
        #expect(SettingsRules.automaticSummaryLabel(translation: .llm(cloud.id), profiles: profiles) == "Same as translation (OpenAI)")
        // A translation service that was deleted: the first one.
        #expect(SettingsRules.automaticSummaryLabel(translation: .llm(UUID()), profiles: profiles) == "Automatic (Ollama)")
    }
}
