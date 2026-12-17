import Foundation

/// Which LLM profile the translation and the meeting summaries use, given the settings and the profiles.
enum LLMProfileResolver {
    /// The translation profile; `nil` for Apple Translation or when the chosen profile no longer exists.
    static func translationProfile(_ choice: TranslationEngineChoice, in profiles: [LLMProfile]) -> LLMProfile? {
        guard let id = choice.profileID else { return nil }
        return profiles.first { $0.id == id }
    }

    /// The summary profile. "Automatic" follows the translation profile when it is an LLM, else the first profile;
    /// a chosen profile that was deleted also falls back to automatic.
    static func summaryProfile(
        _ choice: SummaryProfileChoice, translation: TranslationEngineChoice, in profiles: [LLMProfile]
    ) -> LLMProfile? {
        switch choice {
        case .none: return nil
        case let .profile(id): if let chosen = profiles.first(where: { $0.id == id }) { return chosen }
        case .automatic: break
        }
        return translationProfile(translation, in: profiles) ?? profiles.first
    }
}
