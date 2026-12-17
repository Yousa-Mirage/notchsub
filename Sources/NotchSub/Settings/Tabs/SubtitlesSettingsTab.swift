import SwiftUI

/// Settings → Subtitles: how the notch looks and where it appears.
struct SubtitlesSettingsTab: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Form {
            Section("Appearance") {
                LabeledContent("Text size") {
                    HStack {
                        Slider(value: $settings.fontSize, in: 13 ... 28, step: 1)
                            .accessibilityValue(Text(verbatim: "\(Int(settings.fontSize)) pt"))
                        Text(verbatim: "\(Int(settings.fontSize)) pt").monospacedDigit().frame(width: 44)
                    }
                }
                Toggle("Also show original text", isOn: $settings.showOriginal)
            }

            Section {
                DisplayPicker(settings: settings)
                Toggle("Stay open when clicking outside while listening", isOn: $settings.keepOpenWhileListening)
            } header: {
                Text("Notch")
            } footer: {
                SettingsNote("Hiding the subtitles never stops listening: a red dot next to the notch shows that NotchSub is listening. Click the notch to hide or show them.")
            }
        }
    }
}
