import AppKit
import SwiftUI

/// Settings → Microphone: the optional "me" channel.
///
/// Turning it on asks for microphone permission first; the setting only becomes `true` once access is granted,
/// so the pipeline never starts the microphone without permission.
struct MicrophoneSettingsSection: View {
    @Bindable var settings: AppSettings

    @State private var permission = MicrophonePermission.current
    @State private var requesting = false
    /// The user tried to turn it on in this window (a denial is explained only then, or while the setting is on).
    @State private var attempted = false
    @State private var usingSpeakers = false

    var body: some View {
        Section("Microphone") {
            Toggle("Transcribe my microphone", isOn: Binding(
                get: { settings.transcribeMicrophone },
                set: { setEnabled($0) }
            ))
            .disabled(requesting)
            Text("While subtitles are on, your own speech is transcribed separately and saved in the meeting records as “Me”. Off by default; the microphone is not used otherwise.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if permission == .denied, attempted || settings.transcribeMicrophone {
                VStack(alignment: .leading, spacing: 6) {
                    Label("NotchSub isn’t allowed to use the microphone. Turn it on in System Settings → Privacy & Security → Microphone.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Button("Open Microphone Settings") { NSWorkspace.shared.open(MicrophonePermission.settingsURL) }
                }
                .font(.callout)
            }

            Toggle("Also show my speech in the notch", isOn: $settings.showMySpeech)
                .disabled(!settings.transcribeMicrophone)
            if settings.transcribeMicrophone {
                Text("Your lines are marked “Me” and are not translated.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if usingSpeakers {
                    Label("Your Mac is playing through its built-in speakers. Use headphones so the microphone doesn’t pick up the other people; repeated lines are flagged as echo and hidden.", systemImage: "headphones")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }
        }
        .onAppear(perform: refresh)
        // Coming back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private func refresh() {
        permission = MicrophonePermission.current
        usingSpeakers = OutputRoute.isUsingBuiltInSpeakers()
    }

    private func setEnabled(_ enabled: Bool) {
        guard enabled else {
            settings.transcribeMicrophone = false
            return
        }
        attempted = true
        switch MicrophonePermission.current {
        case .granted:
            settings.transcribeMicrophone = true
        case .denied:
            permission = .denied
        case .undetermined:
            requesting = true
            Task {
                let granted = await MicrophonePermission.request()
                requesting = false
                permission = MicrophonePermission.current
                if granted { settings.transcribeMicrophone = true }
            }
        }
        refresh()
    }
}
