import AppKit
import SwiftUI

/// Settings → General: the languages, the permissions NotchSub needs, and the welcome window.
struct GeneralSettingsTab: View {
    let context: SettingsContext

    @State private var audioAccess = SystemAudioAccessCheck()
    @State private var microphone = MicrophonePermission.current

    var body: some View {
        @Bindable var settings = context.settings
        Form {
            Section {
                Picker("Spoken language", selection: $settings.sourceLanguage) {
                    Text(LanguageOption.auto.name).tag(LanguageOption.auto.code)
                    Divider()
                    ForEach(LanguageOption.spokenLanguages) { Text($0.name).tag($0.code) }
                }
                Picker("Translate to", selection: $settings.targetLanguage) {
                    ForEach(translationTargetOptions(settings, context.translator)) { Text($0.name).tag($0.code) }
                }
                TranslationPackRow(settings: settings, translator: context.translator)
            } header: {
                Text("Languages")
            } footer: {
                if settings.translationEngine == .apple, context.translator.packStatus == .unsupported {
                    SettingsNote("Apple Translation can’t translate between these languages. Choose an AI service in the Translation tab, or another language.")
                }
            }

            Section("Permissions") {
                systemAudioRow
                microphoneRow
            }

            Section {
                LabeledContent {
                    Button("Getting Started…") { context.actions.openWelcome() }
                } label: {
                    Text("Setup guide")
                    Text("Languages, speech recognition and permissions, step by step.")
                }
            }
        }
        .onDisappear { audioAccess.cancel() }
        // Coming back from System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            microphone = MicrophonePermission.current
        }
    }

    // MARK: - System audio recording

    @ViewBuilder
    private var systemAudioRow: some View {
        LabeledContent {
            systemAudioStatus
        } label: {
            Text("System audio recording")
            Text("Needed to hear what your Mac plays. macOS doesn’t tell apps whether it is on, so NotchSub checks by listening while something plays.")
        }
        if let notice = systemAudioNotice {
            Label(notice.message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Button("Check Now") { audioAccess.run() }
                .disabled(audioAccess.state == .checking)
            Button("Open System Settings") { NSWorkspace.shared.open(SystemAudioPermission.settingsURL) }
        }
    }

    @ViewBuilder
    private var systemAudioStatus: some View {
        switch audioAccess.state {
        case .notChecked:
            Text("Not checked").foregroundStyle(.secondary)
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Listening for sound…").foregroundStyle(.secondary)
            }
        case .allowed:
            Text("Allowed ✓").foregroundStyle(.green)
        case .silent(otherAppPlaying: true):
            Text("Probably off").foregroundStyle(.orange)
        case .silent(otherAppPlaying: false):
            Text("Couldn’t confirm: nothing was playing").foregroundStyle(.secondary)
        case let .failed(message):
            Text(message).foregroundStyle(.orange).lineLimit(2).help(message)
        }
    }

    /// The problem the last listening run reported about system audio access, if any.
    private var systemAudioNotice: Notice? {
        context.store.notices.values.first { $0.action == .openSystemAudioSettings }
    }

    // MARK: - Microphone

    @ViewBuilder
    private var microphoneRow: some View {
        LabeledContent {
            switch microphone {
            case .granted: Text("Allowed ✓").foregroundStyle(.green)
            case .denied: Text("Not allowed").foregroundStyle(.orange)
            case .undetermined: Text("Not asked yet").foregroundStyle(.secondary)
            }
        } label: {
            Text("Microphone")
            Text("Used only when “Transcribe my microphone” is on (Meetings tab).")
        }
        if microphone == .denied {
            Button("Open Microphone Settings") { NSWorkspace.shared.open(MicrophonePermission.settingsURL) }
        }
    }
}
