import Foundation
import WhisperKit

/// A language. `code` is a BCP-47 identifier (e.g. "en", "tr", "zh-Hant"); names are displayed in the system language.
struct LanguageOption: Identifiable, Hashable {
    let code: String
    var id: String { code }

    init(code: String) {
        self.code = code
    }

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
        LanguageOption(language: Locale.Language(identifier: Locale.preferredLanguages.first ?? "en"))
            ?? LanguageOption(code: "en")
    }

    /// The bare language code, except Chinese, which keeps its script ("zh-Hans" or "zh-Hant", the scripts
    /// translations differ by); `nil` without a language code.
    init?(language: Locale.Language) {
        guard let code = language.languageCode?.identifier else { return nil }
        if code == "zh" {
            // The maximal identifier adds the script a region implies ("zh-TW" → "zh-Hant-TW").
            self.init(code: language.maximalIdentifier.contains("Hant") ? "zh-Hant" : "zh-Hans")
        } else {
            self.init(code: code)
        }
    }

    /// English name, used in LLM prompts (`zh-Hans` → "Chinese, Simplified").
    var promptName: String {
        Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
    }
}
