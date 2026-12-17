import SwiftUI

/// Settings → Meetings → Meeting Summary: which AI service summarizes meetings, and whether it runs when a meeting
/// ends. Without an AI service there is nothing to choose, so only a button to add one is shown.
struct SummarySettingsSection: View {
    @Bindable var settings: AppSettings
    /// `nil` when the database can't be opened (no AI services, so no summaries).
    var catalog: LLMProfileCatalog?
    /// Opens the AI Services window.
    var addService: () -> Void

    var body: some View {
        let profiles = catalog?.profiles ?? []
        let resolved = LLMProfileResolver.summaryProfile(settings.summaryProfile, translation: settings.translationEngine, in: profiles)
        Section {
            if catalog == nil {
                SettingsNote(verbatim: SettingsRules.databaseUnavailableReason)
            } else if profiles.isEmpty {
                LabeledContent {
                    Button("Add an AI Service…", action: addService)
                } label: {
                    Text("Summaries need an AI service")
                    Text("A local model (such as Ollama) or a cloud service.")
                }
            } else {
                Picker("Summarize with", selection: $settings.summaryProfile) {
                    Text(SettingsRules.automaticSummaryLabel(translation: settings.translationEngine, profiles: profiles))
                        .tag(SummaryProfileChoice.automatic)
                    Text("Off").tag(SummaryProfileChoice.none)
                    Divider()
                    ForEach(profiles) { profile in
                        Text(profile.pickerLabel).tag(SummaryProfileChoice.profile(profile.id))
                    }
                }
                Toggle("Summarize automatically when a meeting ends", isOn: $settings.autoSummarize)
                    .disabled(resolved == nil)
                if let resolved {
                    SummaryPrivacyNote(profile: resolved)
                    SettingsNote("Summaries list key points, decisions and action items, and are saved with the meeting. Meetings shorter than \(SummaryPrompt.minimumSentencesForAutoRun) sentences are not summarized automatically.")
                }
            }
        } header: {
            Text("Meeting Summary")
        }
    }
}
