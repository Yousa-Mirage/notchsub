import AppKit
import SwiftUI

/// Step 3: the System Audio Recording permission (asked now, with a check that NotchSub hears the Mac) and the
/// optional microphone channel.
struct WelcomePermissionsStep: View {
    let model: WelcomeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            WelcomeStepHeader(
                title: "Permissions",
                detail: "NotchSub needs to hear the sound your Mac plays. It doesn’t use the microphone unless you turn it on below."
            )
            GroupBox {
                SystemAudioAccessRow(check: model.audioAccess)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GroupBox {
                MicrophoneOptionRow(settings: model.settings)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onDisappear { model.audioAccess.cancel() }
    }
}

/// "Allow System Audio Recording": starts a short check that shows the macOS prompt and listens for sound.
private struct SystemAudioAccessRow: View {
    let check: SystemAudioAccessCheck

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("System audio recording").fontWeight(.semibold)
            Text("macOS asks once whether NotchSub may record system audio. Play something with sound, such as a video, while NotchSub checks, so it can confirm that it hears your Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                switch check.state {
                case .notChecked:
                    Button("Allow System Audio Recording") { check.run() }
                case .checking:
                    ProgressView().controlSize(.small)
                    Text("Listening for sound…").foregroundStyle(.secondary)
                case .allowed:
                    Label("NotchSub can hear your Mac", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case let .silent(otherAppPlaying):
                    Label(
                        otherAppPlaying
                            ? String(localized: "Sound is playing but NotchSub hears only silence: access is probably off.")
                            : String(localized: "Nothing was playing, so access couldn’t be confirmed."),
                        systemImage: otherAppPlaying ? "exclamationmark.triangle.fill" : "questionmark.circle"
                    )
                    .foregroundStyle(otherAppPlaying ? .orange : .secondary)
                case let .failed(message):
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            switch check.state {
            case .silent, .failed:
                HStack {
                    Button("Check Again") { check.run() }
                    Button("Open System Settings") { NSWorkspace.shared.open(SystemAudioPermission.settingsURL) }
                }
                Text("In System Settings → Privacy & Security → Screen & System Audio Recording, turn on NotchSub under “System Audio Recording Only”. If macOS offers to quit and reopen NotchSub, do so: the change applies after a restart.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            default:
                EmptyView()
            }
        }
    }
}

/// The optional "Transcribe my microphone" channel; turning it on asks for microphone access.
private struct MicrophoneOptionRow: View {
    @Bindable var settings: AppSettings
    @State private var permission = MicrophonePermission.current
    @State private var requesting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Transcribe my microphone", isOn: Binding(
                get: { settings.transcribeMicrophone },
                set: { setEnabled($0) }
            ))
            .fontWeight(.semibold)
            .disabled(requesting)
            Text("Optional. Your own speech is transcribed separately and saved in the meeting records as “Me”. Use headphones so the microphone doesn’t pick up the others.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if permission == .denied {
                HStack {
                    Text("Microphone access is off.").foregroundStyle(.orange)
                    Button("Open System Settings") { NSWorkspace.shared.open(MicrophonePermission.settingsURL) }
                }
                .font(.callout)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permission = MicrophonePermission.current
        }
    }

    private func setEnabled(_ enabled: Bool) {
        guard enabled else {
            settings.transcribeMicrophone = false
            return
        }
        requesting = true
        Task {
            permission = await MicrophonePermission.enableTranscription(settings)
            requesting = false
        }
    }
}
