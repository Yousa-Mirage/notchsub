import SwiftUI

/// Settings → Meeting Summary: which LLM profile summarizes meetings, and whether it runs when a meeting ends.
struct SummarySettingsSection: View {
    @Bindable var settings: AppSettings
    /// `nil` when the database can't be opened (no LLM profiles, so no summaries).
    var catalog: LLMProfileCatalog?

    var body: some View {
        let profiles = catalog?.profiles ?? []
        let automatic = LLMProfileResolver.summaryProfile(.automatic, translation: settings.translationEngine, in: profiles)
        let resolved = LLMProfileResolver.summaryProfile(settings.summaryProfile, translation: settings.translationEngine, in: profiles)
        Section("Meeting Summary") {
            Picker("Summarize with", selection: $settings.summaryProfile) {
                Text(automatic.map { String(localized: "Automatic (\($0.name))") } ?? String(localized: "Automatic"))
                    .tag(SummaryProfileChoice.automatic)
                Text("None").tag(SummaryProfileChoice.none)
                if !profiles.isEmpty {
                    Divider()
                    ForEach(profiles) { profile in
                        Text(profile.pickerLabel).tag(SummaryProfileChoice.profile(profile.id))
                    }
                }
            }
            .disabled(catalog == nil)
            Toggle("Summarize automatically when a meeting ends", isOn: $settings.autoSummarize)
                .disabled(resolved == nil)
            if let resolved {
                SummaryPrivacyNote(profile: resolved)
                Text("Summaries list key points, decisions and action items, and are saved with the meeting. Meetings shorter than \(SummaryPrompt.minimumSentencesForAutoRun) sentences are not summarized automatically.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if settings.summaryProfile != .none {
                Text("Summaries need an LLM service, local (such as Ollama) or remote. Add one with “LLM Services…” above.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
