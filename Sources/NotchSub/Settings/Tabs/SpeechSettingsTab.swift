import SwiftUI

/// Settings → Speech Recognition: the engine, the Whisper model, Apple Speech's languages, and (under Advanced)
/// where Whisper models are downloaded from.
struct SpeechSettingsTab: View {
    let context: SettingsContext

    @State private var showingModels = false
    @State private var showingAdvanced = false

    private var settings: AppSettings { context.settings }
    private var speechAssets: SpeechAssetManager { context.speechAssets }

    var body: some View {
        @Bindable var settings = context.settings
        let support = SettingsRules.appleSpeechSupport(
            source: settings.source, stateLanguageCode: speechAssets.languageCode,
            locale: speechAssets.locale, status: speechAssets.status
        )
        let whisperUnused = SettingsRules.whisperModelUnusedReason(
            engine: settings.transcriptionEngine, appleSpeechSupported: support, source: settings.source
        )
        Form {
            Section {
                Picker("Engine", selection: $settings.transcriptionEngine) {
                    ForEach(TranscriptionEngineKind.allCases) { Text($0.name).tag($0) }
                }
                if let fallback = fallback(support) {
                    SettingsNote(verbatim: fallback.message)
                }
                LabeledContent("Status") {
                    Text(SettingsRules.engineStatus(context.store.engineState)).foregroundStyle(.secondary)
                }
                if context.store.engineState == .loading {
                    SettingsNote("The first time a model is used, macOS compiles it for the Neural Engine. This can take a few minutes; later launches are fast.")
                }
            } footer: {
                SettingsNote("Apple Speech is quick to set up but needs a specific spoken language. Whisper works with 99 languages and can detect the language.")
            }

            Section("Whisper") {
                // Only downloaded models are listed (plus the selected one); downloads live in Manage Models.
                Picker("Model", selection: $settings.modelVariant) {
                    ForEach(context.models.pickerVariants, id: \.self) { Text(context.models.pickerLabel(for: $0)).tag($0) }
                }
                .disabled(whisperUnused != nil)
                if let whisperUnused {
                    SettingsNote(verbatim: whisperUnused)
                }
                Button("Manage Models…") { showingModels = true }
            }

            SpeechAssetSection(settings: settings, manager: speechAssets)

            Section {
                DisclosureGroup("Advanced", isExpanded: $showingAdvanced) {
                    WhisperDownloadSource(settings: settings, models: context.models)
                }
            }
        }
        .sheet(isPresented: $showingModels) {
            ModelsSettingsView(settings: settings, manager: context.models)
        }
    }

    /// Why Whisper runs although Apple Speech is selected.
    private func fallback(_ support: Bool?) -> TranscriptionFallback? {
        guard settings.transcriptionEngine == .speech else { return nil }
        if settings.source == .auto { return .automaticLanguage }
        if support == false { return .unsupportedLanguage(settings.source.code) }
        return nil
    }
}

/// Where Whisper models are downloaded from: Hugging Face, the hf-mirror.com mirror, or another address.
struct WhisperDownloadSource: View {
    @Bindable var settings: AppSettings
    let models: ModelManager

    var body: some View {
        TextField("Download Whisper models from", text: $settings.modelEndpoint, prompt: Text(verbatim: ModelHub.defaultEndpoint))
            .onSubmit { models.refreshCatalog() }
        HStack {
            Button("Hugging Face") { setEndpoint("") }
            Button { setEndpoint(ModelHub.mirrorEndpoint) } label: { Text(verbatim: "hf-mirror.com") }
        }
        if ModelHub.normalizedEndpoint(settings.modelEndpoint) == nil {
            Text("This address is not valid. The official Hugging Face address will be used.")
                .font(.callout)
                .foregroundStyle(.orange)
        }
        SettingsNote("If huggingface.co is slow or blocked, use a mirror such as https://hf-mirror.com. Leave empty for the official address.")
    }

    private func setEndpoint(_ value: String) {
        settings.modelEndpoint = value
        models.refreshCatalog()
    }
}
