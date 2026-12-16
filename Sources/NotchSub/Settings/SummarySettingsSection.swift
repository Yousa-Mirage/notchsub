import SwiftUI

/// Settings → Meeting Summary: which LLM profile summarizes meetings, and whether it runs when a meeting ends.
struct SummarySettingsSection: View {
    @Bindable var settings: AppSettings
    /// `nil` when the database can't be opened (no LLM profiles, so no summaries).
    var llmServices: LLMServicesModel?

    var body: some View {
        let profiles = llmServices?.profiles ?? []
        let automatic = MeetingSummaryService.resolveProfile(
            choice: AppSettings.automaticSummaryProfile, translationProfileID: settings.translationProfileID, profiles: profiles
        )
        let resolved = MeetingSummaryService.resolveProfile(
            choice: settings.summaryProfile, translationProfileID: settings.translationProfileID, profiles: profiles
        )
        Section("Meeting Summary") {
            Picker("Summarize with", selection: $settings.summaryProfile) {
                Text(automatic.map { String(localized: "Automatic (\($0.name))") } ?? String(localized: "Automatic"))
                    .tag(AppSettings.automaticSummaryProfile)
                Text("None").tag(AppSettings.noSummaryProfile)
                if !profiles.isEmpty {
                    Divider()
                    ForEach(profiles) { profile in
                        Text(profile.isLocal ? profile.name : "\(profile.name) ☁︎").tag(profile.id.uuidString)
                    }
                }
            }
            .disabled(llmServices == nil)
            Toggle("Summarize automatically when a meeting ends", isOn: $settings.autoSummarize)
                .disabled(resolved == nil)
            if let resolved {
                SummaryPrivacyNote(profile: resolved)
                Text("Summaries list key points, decisions and action items, and are saved with the meeting. Meetings shorter than \(SummaryPrompt.minimumSentencesForAutoRun) sentences are not summarized automatically.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if settings.summaryProfile != AppSettings.noSummaryProfile {
                Text("Summaries need an LLM service, local (such as Ollama) or remote. Add one with “LLM Services…” above.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
