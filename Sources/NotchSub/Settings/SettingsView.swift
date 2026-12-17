import AppKit
import SwiftUI
import Translation

/// What the settings window asks the app to do.
struct SettingsActions {
    var languagesChanged: () -> Void
    var translationEngineChanged: () -> Void
    var modelChanged: () -> Void
    /// Font size, original-text visibility or display mode changed.
    var appearanceChanged: () -> Void
    var openLLMServices: () -> Void
    var openGlossary: () -> Void
}

struct SettingsView: View {
    @Bindable var settings: AppSettings
    let store: SubtitleStore
    let translator: AppleTranslator
    /// The LLM service list; `nil` when the database can't be opened (only Apple translation is available).
    var llmServices: LLMServicesModel?
    let actions: SettingsActions

    @State private var downloadConfig: TranslationSession.Configuration?
    @State private var showingModels = false
    private var models: ModelManager { .shared }

    var body: some View {
        Form {
            Section("Languages") {
                Picker("Spoken language", selection: $settings.sourceLanguage) {
                    Text(LanguageOption.auto.name).tag(LanguageOption.auto.code)
                    Divider()
                    ForEach(LanguageOption.spokenLanguages) { Text($0.name).tag($0.code) }
                }
                Picker("Translate to", selection: $settings.targetLanguage) {
                    ForEach(targetOptions) { Text($0.name).tag($0.code) }
                }
                LabeledContent("Translation pack") {
                    HStack {
                        Text(packStatusText)
                            .foregroundStyle(translator.packStatus == .installed ? .green : .secondary)
                        if translator.packStatus == .notInstalled {
                            Button("Download") { requestDownload() }
                        }
                    }
                }
            }

            Section("Translation engine") {
                Picker("Translate sentences with", selection: $settings.translationEngine) {
                    Text("Apple Translation (on-device)").tag(TranslationEngineChoice.apple)
                    if let profiles = llmServices?.profiles, !profiles.isEmpty {
                        Divider()
                        ForEach(profiles) { profile in
                            Text(profile.isLocal ? profile.name : "\(profile.name) ☁︎").tag(TranslationEngineChoice.llm(profile.id))
                        }
                    }
                }
                .disabled(llmServices == nil)
                if let profile = llmServices?.profile(id: settings.translationEngine.profileID) {
                    PrivacyNote(profile: profile)
                    Text("Unfinished live text is still translated by Apple Translation. If the LLM fails or takes too long, the sentence falls back to Apple Translation.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Button("LLM Services…") { actions.openLLMServices() }
                    Button("Glossary…") { actions.openGlossary() }
                }
                .disabled(llmServices == nil)
            }

            Section("Speech recognition (on-device)") {
                Picker("Speech recognition engine", selection: $settings.transcriptionEngine) {
                    ForEach(TranscriptionEngineKind.allCases) { Text($0.name).tag($0) }
                }
                if let fallback = store.transcriptionFallback {
                    Text(fallback.message).font(.callout).foregroundStyle(.secondary)
                }
                // List only downloaded models (the currently selected one is kept even if not on disk); download and delete live in "Manage Models".
                Picker("Whisper model", selection: $settings.modelVariant) {
                    ForEach(models.pickerVariants, id: \.self) { Text(models.pickerLabel(for: $0)).tag($0) }
                }
                LabeledContent("Status") { Text(engineStatusText).foregroundStyle(.secondary) }
                if store.engineState == .loading {
                    Text("The first time a model is used, macOS compiles it for the Neural Engine. This can take a few minutes; later launches are fast.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Button("Manage Models…") { showingModels = true }
            }

            Section("Meeting Records") {
                Toggle("Save meeting audio", isOn: $settings.archiveAudio)
                Text("Audio is stored on this Mac as AAC (about 14 MB per hour) so meetings can be replayed or transcribed again. Takes effect from the next session.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            SummarySettingsSection(settings: settings, llmServices: llmServices)

            MicrophoneSettingsSection(settings: settings)

            Section("Appearance") {
                LabeledContent("Text size") {
                    HStack {
                        Slider(value: $settings.fontSize, in: 13 ... 28, step: 1)
                        Text(verbatim: "\(Int(settings.fontSize)) pt").monospacedDigit().frame(width: 44)
                    }
                }
                Toggle("Also show original text", isOn: $settings.showOriginal)
                Toggle("Stay open when clicking outside while listening", isOn: $settings.keepOpenWhileListening)
                DisplayPicker(settings: settings)
            }

            Section {
                Text("NotchSub listens to audio your Mac plays. It uses the microphone only if you turn on “Transcribe my microphone” above. On first launch macOS asks for “System Audio Recording” permission. If you denied it, go to System Settings → Privacy & Security → Screen & System Audio Recording.")
                .font(.callout)
                .foregroundStyle(.secondary)
                Button("Open Privacy Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: settings.sourceLanguage) { actions.languagesChanged() }
        .onChange(of: settings.targetLanguage) { actions.languagesChanged() }
        .onChange(of: settings.translationEngine) { actions.translationEngineChanged() }
        .onChange(of: settings.modelVariant) { actions.modelChanged() }
        .onChange(of: settings.transcriptionEngine) { actions.modelChanged() }
        .onChange(of: settings.fontSize) { actions.appearanceChanged() }
        .onChange(of: settings.showOriginal) { actions.appearanceChanged() }
        .onChange(of: settings.displayMode) { actions.appearanceChanged() }
        // After the engine finishes downloading the current model itself, rescan so the picker can show its size (not scanned while downloading).
        .onChange(of: store.engineState) { _, state in
            if case .downloading = state { return }
            models.refresh()
        }
        .sheet(isPresented: $showingModels) {
            ModelsSettingsView(settings: settings, manager: models, store: store, onModelChanged: actions.modelChanged)
        }
        .task { await translator.refreshStatus() }
        .translationTask(downloadConfig) { session in
            try? await session.prepareTranslation()
            await translator.refreshStatus()
            downloadConfig = nil
        }
    }

    /// Show the selected language even if it is not in the list (e.g. an unsupported system language).
    private var targetOptions: [LanguageOption] {
        let list = translator.targetLanguages
        return list.contains(settings.target) ? list : [settings.target] + list
    }

    private func requestDownload() {
        let source = settings.source == .auto ? Locale.Language(identifier: "en") : settings.source.localeLanguage
        downloadConfig = TranslationSession.Configuration(source: source, target: settings.target.localeLanguage)
    }

    private var packStatusText: String {
        switch translator.packStatus {
        case .installed: String(localized: "Installed ✓")
        case .notInstalled: String(localized: "Not installed")
        case .unsupported: String(localized: "Not supported")
        case .sameLanguage: String(localized: "Not needed (same language)")
        case .unknown: String(localized: "Checking…")
        }
    }

    private var engineStatusText: String {
        switch store.engineState {
        case .idle: String(localized: "Idle")
        case let .downloading(progress): String(localized: "Downloading \(Int(progress * 100))%")
        case .loading: String(localized: "Preparing…")
        case .ready: String(localized: "Ready ✓")
        case let .failed(message): String(localized: "Error: \(message)")
        }
    }
}
