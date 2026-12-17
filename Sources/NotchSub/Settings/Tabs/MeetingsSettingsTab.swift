import SwiftUI

/// Settings → Meetings: meeting records, summaries, and the user's own microphone ("Me").
struct MeetingsSettingsTab: View {
    let context: SettingsContext

    var body: some View {
        @Bindable var settings = context.settings
        Form {
            Section {
                Toggle("Save meeting audio", isOn: $settings.archiveAudio)
                SettingsNote("Audio is stored on this Mac as AAC (about 14 MB per hour) so meetings can be replayed or transcribed again. Takes effect from the next session.")
                HStack {
                    Button("Open Meeting Records…") { context.actions.openMeetingRecords() }
                    Button("Back Up All Meeting Records…") { context.actions.backUpMeetingRecords() }
                }
                .disabled(!context.hasDatabase)
                if !context.hasDatabase {
                    SettingsNote(verbatim: SettingsRules.databaseUnavailableReason)
                }
            } header: {
                Text("Meeting Records")
            }

            SummarySettingsSection(settings: settings, catalog: context.catalog, addService: context.actions.openLLMServices)

            MicrophoneSettingsSection(settings: settings)
        }
    }
}
