import SwiftUI

/// Settings → Translation: Apple Translation or an AI service, the glossary, and the AI services.
struct TranslationSettingsTab: View {
    let context: SettingsContext

    var body: some View {
        @Bindable var settings = context.settings
        let profiles = context.catalog?.profiles ?? []
        let profile = LLMProfileResolver.translationProfile(settings.translationEngine, in: profiles)
        Form {
            Section {
                Picker("Translate sentences with", selection: $settings.translationEngine) {
                    Text("Apple Translation (on this Mac)").tag(TranslationEngineChoice.apple)
                    if !profiles.isEmpty {
                        Divider()
                        ForEach(profiles) { profile in
                            Text(profile.pickerLabel).tag(TranslationEngineChoice.llm(profile.id))
                        }
                    }
                }
                .disabled(context.catalog == nil)
                if let profile {
                    TranslationPrivacyNote(profile: profile)
                    SettingsNote("Unfinished live text is still translated by Apple Translation. If the AI service fails or takes too long, the sentence falls back to Apple Translation.")
                } else if context.catalog == nil {
                    SettingsNote(verbatim: SettingsRules.databaseUnavailableReason)
                } else if profiles.isEmpty {
                    LabeledContent {
                        Button("Add an AI Service…") { context.actions.openLLMServices() }
                    } label: {
                        Text("AI translation")
                        Text("Translate with a local model (Ollama, LM Studio, Apple Intelligence) or a cloud service.")
                    }
                }
            } header: {
                Text("Translation engine")
            } footer: {
                if profile == nil {
                    SettingsNote("Apple Translation runs on this Mac. It needs the languages downloaded (General tab).")
                }
            }

            Section {
                let reason = SettingsRules.glossaryUnavailableReason(
                    translation: settings.translationEngine, hasDatabase: context.catalog != nil
                )
                LabeledContent {
                    Button("Glossary…") { context.actions.openGlossary() }
                        .disabled(reason != nil)
                } label: {
                    Text("Glossary")
                    Text(reason ?? String(localized: "Fixed translations for names and terms."))
                }
            }

            // Without services, "Add an AI Service…" above opens the same window.
            if context.catalog == nil || !profiles.isEmpty {
                aiServicesSection
            }
        }
    }

    private var aiServicesSection: some View {
        Section {
            LabeledContent {
                Button("AI Services…") { context.actions.openLLMServices() }
                    .disabled(context.catalog == nil)
            } label: {
                Text("AI services")
                Text(context.catalog == nil
                    ? SettingsRules.databaseUnavailableReason
                    : String(localized: "Local or cloud AI models for translation and meeting summaries."))
            }
        }
    }
}
