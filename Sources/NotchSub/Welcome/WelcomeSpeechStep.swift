import SwiftUI

/// Step 2: the speech recognition engine. Recommends Apple Speech when it supports the spoken language (a small
/// system download) and offers the Whisper model (a large download, every language). Nothing downloads until a
/// button is clicked.
struct WelcomeSpeechStep: View {
    let model: WelcomeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            WelcomeStepHeader(
                title: "Speech recognition",
                detail: "NotchSub turns speech into text on this Mac. Choose an engine; nothing is downloaded until you click."
            )
            AppleSpeechOption(model: model)
            WhisperOption(model: model)
            if !model.speechRecognitionReady {
                Label("Subtitles can start once the selected engine is ready.", systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: model.settings.sourceLanguage) {
            await model.speechAssets.refresh(languageCode: model.settings.source.recognitionCode)
        }
    }
}

/// A selectable engine: title, badges, description and a status/action row.
private struct EngineOption<Status: View>: View {
    let title: LocalizedStringKey
    let detail: Text
    let isRecommended: Bool
    let isSelected: Bool
    @ViewBuilder let status: Status

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(title).fontWeight(.semibold)
                    if isRecommended {
                        Text("Recommended")
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.tint.opacity(0.15), in: Capsule())
                    }
                    Spacer()
                    if isSelected {
                        Label("Selected", systemImage: "checkmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.green)
                    }
                }
                detail
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                status
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct AppleSpeechOption: View {
    let model: WelcomeModel

    private var speechAssets: SpeechAssetManager { model.speechAssets }

    var body: some View {
        let supported = model.appleSpeechSupported
        EngineOption(
            title: "Apple Speech",
            detail: Text("Ready in seconds: macOS downloads a small language model once and shares it with other apps. Needs a specific spoken language."),
            isRecommended: supported == true,
            isSelected: supported == true && model.settings.transcriptionEngine == .speech
        ) {
            switch supported {
            case nil:
                ProgressView().controlSize(.small)
            case false?:
                Text(unsupportedText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case true?:
                availableRow
            }
        }
    }

    private var unsupportedText: String {
        if model.settings.source == .auto {
            return String(localized: "Choose a spoken language in step 1 to use Apple Speech; it can’t detect the language.")
        }
        return String(localized: "Apple Speech doesn’t support \(model.settings.source.name). Use Whisper below.")
    }

    @ViewBuilder
    private var availableRow: some View {
        HStack(spacing: 10) {
            switch model.appleSpeechStatus {
            case .downloading?:
                if let fraction = speechAssets.downloadProgress {
                    ProgressView(value: fraction).frame(width: 160)
                    Text(verbatim: "\(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Downloading…").foregroundStyle(.secondary)
                }
            case .installed?:
                Text("Installed ✓").foregroundStyle(.green)
                if model.settings.transcriptionEngine != .speech {
                    Button("Use Apple Speech") { model.useAppleSpeech() }
                }
            case .notInstalled(onDevice: true)?:
                Text("Already on this Mac").foregroundStyle(.secondary)
                Button("Use Apple Speech") { model.useAppleSpeech() }
            case .notInstalled(onDevice: false)?:
                Button("Download and Use Apple Speech") { model.useAppleSpeech() }
            case .unsupported?, nil:
                EmptyView()
            }
        }
        if let error = speechAssets.errorMessage {
            Text(error).font(.caption).foregroundStyle(.red)
        }
    }
}

private struct WhisperOption: View {
    let model: WelcomeModel

    var body: some View {
        @Bindable var settings = model.settings
        EngineOption(
            title: "Whisper",
            detail: Text("Works with 99 languages and can detect the language. Model: \(ModelManager.displayName(for: model.whisperVariant)) (\(sizeText))."),
            isRecommended: model.appleSpeechSupported == false,
            isSelected: model.settings.transcriptionEngine == .whisper || model.appleSpeechSupported == false
        ) {
            HStack(spacing: 10) {
                statusRow
            }
            if let error = model.models.errors[model.whisperVariant] {
                Text(error).font(.caption).foregroundStyle(.red).lineLimit(3)
            }
            Picker("Download from", selection: $settings.modelEndpoint) {
                Text("Hugging Face").tag("")
                Text(verbatim: "hf-mirror.com").tag(ModelHub.mirrorEndpoint)
                if !Self.knownEndpoints.contains(settings.modelEndpoint) {
                    Text(verbatim: settings.modelEndpoint).tag(settings.modelEndpoint)
                }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .disabled(model.whisperStatus.isDownloading)
            Text("If huggingface.co is slow or blocked where you are, use the mirror.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private static let knownEndpoints = ["", ModelHub.mirrorEndpoint]

    private var sizeText: String {
        ModelOption.find(model.whisperVariant)?.detail ?? model.whisperVariant
    }

    @ViewBuilder
    private var statusRow: some View {
        switch model.whisperStatus {
        case .notDownloaded:
            Button("Download Whisper Model") { model.useWhisper() }
        case let .downloading(fraction):
            ProgressView(value: fraction).frame(width: 160)
            Text(verbatim: "\(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
            Button("Cancel") { model.cancelWhisperDownload() }
        case .incomplete:
            Text("Download interrupted").foregroundStyle(.orange)
            Button("Resume Download") { model.useWhisper() }
        case .installed, .inUse:
            Text("Downloaded ✓").foregroundStyle(.green)
            if model.settings.transcriptionEngine != .whisper, model.appleSpeechSupported == true {
                Button("Use Whisper") { model.useWhisper() }
            }
        }
    }
}

extension ModelManager.Status {
    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}
