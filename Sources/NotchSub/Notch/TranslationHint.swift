import Foundation

/// The hint below the subtitles when Apple Translation can't translate the current languages, with a button that
/// opens the Settings tab where that can be fixed.
struct TranslationHint: Equatable {
    var message: String
    var actionTitle: String
    var tab: SettingsTab

    /// - Parameters:
    ///   - usesAI: an AI service translates confirmed sentences (it doesn't need Apple's offline languages).
    ///   - aiAvailable: AI services can be set up (the database opened).
    static func make(
        packStatus: AppleTranslator.PackStatus, usesAI: Bool, aiAvailable: Bool, targetName: String
    ) -> TranslationHint? {
        switch packStatus {
        case .notInstalled:
            // Downloading helps: Apple Translation translates the live text (and every sentence without AI).
            return TranslationHint(
                message: String(localized: "\(targetName) isn’t downloaded for offline translation"),
                actionTitle: String(localized: "Download in Settings"),
                tab: .general
            )
        case .unsupported:
            // Downloading can't help. With an AI service the sentences are translated anyway.
            guard !usesAI else { return nil }
            return TranslationHint(
                message: String(localized: "Apple Translation can’t translate this language pair"),
                actionTitle: aiAvailable ? String(localized: "Use an AI Service…") : String(localized: "Change Languages…"),
                tab: aiAvailable ? .translation : .general
            )
        case .installed, .sameLanguage, .unknown:
            return nil
        }
    }
}
