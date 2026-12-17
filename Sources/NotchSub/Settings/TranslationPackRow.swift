import SwiftUI
import Translation

/// "Offline translation languages: Downloaded ✓ / Not downloaded [Download]" for the current language pair.
/// Download asks macOS to download Apple's offline translation languages (macOS shows its own confirmation).
struct TranslationPackRow: View {
    let settings: AppSettings
    let translator: AppleTranslator

    @State private var downloadConfig: TranslationSession.Configuration?

    var body: some View {
        LabeledContent("Offline translation languages") {
            HStack {
                Text(statusText)
                    .foregroundStyle(translator.packStatus == .installed ? .green : .secondary)
                if translator.packStatus == .notInstalled {
                    Button("Download") { requestDownload() }
                }
            }
        }
        .task { await translator.refreshStatus() }
        .translationTask(downloadConfig) { session in
            try? await session.prepareTranslation()
            await translator.refreshStatus()
            downloadConfig = nil
        }
    }

    private func requestDownload() {
        let source = settings.source == .auto ? Locale.Language(identifier: "en") : settings.source.localeLanguage
        downloadConfig = TranslationSession.Configuration(source: source, target: settings.target.localeLanguage)
    }

    private var statusText: String {
        switch translator.packStatus {
        case .installed: String(localized: "Downloaded ✓")
        case .notInstalled: String(localized: "Not downloaded")
        case .unsupported: String(localized: "Not supported")
        case .sameLanguage: String(localized: "Not needed (same language)")
        case .unknown: String(localized: "Checking…")
        }
    }
}

/// The target languages Apple can translate into on this Mac, with the current one even if it isn't among them
/// (e.g. an unsupported system language).
@MainActor
func translationTargetOptions(_ settings: AppSettings, _ translator: AppleTranslator) -> [LanguageOption] {
    let list = translator.targetLanguages
    return list.contains(settings.target) ? list : [settings.target] + list
}
