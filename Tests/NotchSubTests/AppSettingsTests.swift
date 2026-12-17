import Foundation
import Testing
@testable import NotchSub

@MainActor
@Suite struct AppSettingsTests {
    private func scratchDefaults() -> UserDefaults {
        let name = "notchsub-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func microphoneIsOffByDefault() {
        let settings = AppSettings(defaults: scratchDefaults())
        #expect(settings.transcribeMicrophone == false)
        #expect(settings.showMySpeech == false)
    }

    @Test func microphoneSettingsPersist() {
        let defaults = scratchDefaults()
        let settings = AppSettings(defaults: defaults)
        settings.transcribeMicrophone = true
        settings.showMySpeech = true
        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.transcribeMicrophone)
        #expect(reloaded.showMySpeech)
    }

    @Test func defaults() {
        let settings = AppSettings(defaults: scratchDefaults())
        let system = LanguageOption.system
        #expect(settings.targetLanguage == system.code)
        #expect(settings.sourceLanguage == (system.baseCode == "en" ? LanguageOption.auto.code : "en"))
        #expect(settings.modelVariant == ModelOption.default.variant)
        #expect(settings.fontSize == 17)
        #expect(settings.showOriginal)
        #expect(settings.keepOpenWhileListening)
        #expect(settings.displayMode == .auto)
        #expect(settings.archiveAudio)
        #expect(settings.translationEngine == .apple)
        #expect(settings.modelEndpoint.isEmpty)
        #expect(settings.transcriptionEngine == .default)
        #expect(settings.summaryProfile == .automatic)
        #expect(!settings.autoSummarize)
        #expect(!settings.setupCompleted)
    }

    @Test func choicesPersistUnderTheirStoredValues() {
        let defaults = scratchDefaults()
        let settings = AppSettings(defaults: defaults)
        let id = UUID()
        settings.translationEngine = .llm(id)
        settings.summaryProfile = .none
        #expect(defaults.string(forKey: SettingsKey.translationEngine) == id.uuidString)
        #expect(defaults.string(forKey: SettingsKey.summaryProfile) == "none")
        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.translationEngine == .llm(id))
        #expect(reloaded.summaryProfile == .none)

        settings.translationEngine = .apple
        settings.summaryProfile = .profile(id)
        #expect(defaults.string(forKey: SettingsKey.translationEngine) == "apple")
        #expect(defaults.string(forKey: SettingsKey.summaryProfile) == id.uuidString)
    }

    @Test func translationEngineEncoding() {
        let id = UUID()
        #expect(TranslationEngineChoice(storageValue: "apple") == .apple)
        #expect(TranslationEngineChoice(storageValue: nil) == .apple)
        #expect(TranslationEngineChoice(storageValue: "garbage") == .apple)
        #expect(TranslationEngineChoice(storageValue: id.uuidString) == .llm(id))
        #expect(TranslationEngineChoice.llm(id).profileID == id)
        #expect(TranslationEngineChoice.apple.profileID == nil)
    }

    @Test func summaryProfileEncoding() {
        let id = UUID()
        #expect(SummaryProfileChoice(storageValue: nil) == .automatic)
        #expect(SummaryProfileChoice(storageValue: "") == .automatic)
        #expect(SummaryProfileChoice(storageValue: "garbage") == .automatic)
        #expect(SummaryProfileChoice(storageValue: "none") == .none)
        #expect(SummaryProfileChoice(storageValue: id.uuidString) == .profile(id))
        for choice in [SummaryProfileChoice.automatic, .none, .profile(id)] {
            #expect(SummaryProfileChoice(storageValue: choice.storageValue) == choice)
        }
    }

    @Test func snapshotReadsWhatTheAppStored() {
        // (Whether an unset target reads as `nil` can't be tested here: registered defaults are process-wide.)
        let defaults = scratchDefaults()
        let settings = AppSettings(defaults: defaults)
        let id = UUID()
        settings.targetLanguage = "ja"
        settings.modelEndpoint = "https://mirror.example"
        settings.translationEngine = .llm(id)
        settings.summaryProfile = .none
        let snapshot = AppSettings.snapshot(defaults)
        #expect(snapshot.targetLanguage == "ja")
        #expect(snapshot.modelEndpoint == "https://mirror.example")
        #expect(snapshot.translationEngine == .llm(id))
        #expect(snapshot.summaryProfile == .none)
    }

    @Test(arguments: [
        ("zh-Hans", "zh-Hans"), ("zh-Hant", "zh-Hant"), ("zh-CN", "zh-Hans"), ("zh-TW", "zh-Hant"),
        ("zh-HK", "zh-Hant"), ("zh", "zh-Hans"), ("en-GB", "en"), ("ja-JP", "ja"),
    ])
    func languageOptionFromALocale(identifier: String, code: String) {
        #expect(LanguageOption(language: Locale.Language(identifier: identifier))?.code == code)
    }
}
