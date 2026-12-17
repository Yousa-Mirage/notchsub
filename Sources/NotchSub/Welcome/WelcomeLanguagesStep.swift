import SwiftUI

/// Step 1: the spoken language, the translation language and Apple's offline translation languages for the pair.
struct WelcomeLanguagesStep: View {
    @Bindable var model: WelcomeModel

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 16) {
            WelcomeStepHeader(
                title: "Welcome to NotchSub",
                detail: "NotchSub shows live subtitles and translations of what your Mac plays, for example a video call, in a panel below the notch. Everything runs on this Mac. First, choose your languages."
            )
            Form {
                Picker("What language do people speak in your meetings?", selection: $settings.sourceLanguage) {
                    Text(LanguageOption.auto.name).tag(LanguageOption.auto.code)
                    Divider()
                    ForEach(LanguageOption.spokenLanguages) { Text($0.name).tag($0.code) }
                }
                Picker("Translate into", selection: $settings.targetLanguage) {
                    ForEach(translationTargetOptions(settings, model.translator)) { Text($0.name).tag($0.code) }
                }
                TranslationPackRow(settings: settings, translator: model.translator)
            }
            .formStyle(.grouped)
            Text("Apple Translation works on this Mac once the languages are downloaded. You can change all of this later in Settings.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .task { await model.translator.loadTargetLanguages() }
    }
}
