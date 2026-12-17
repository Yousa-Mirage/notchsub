import Foundation
import Observation

/// State of the welcome window: the current step and what the steps need from the app. The window opens at the
/// first launch (until `AppSettings.setupCompleted`), from the menu bar ("Getting Started…"), and at the speech step
/// when Start finds no usable speech recognition model.
///
/// Nothing is downloaded until the user clicks a button in it.
@MainActor
@Observable
final class WelcomeModel {
    enum Step: Int, CaseIterable, Comparable {
        case languages
        case speech
        case permissions
        case done

        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

        /// The steps with settings (the done step is not counted).
        static let settingSteps: [Step] = [.languages, .speech, .permissions]
    }

    var step: Step = .languages {
        didSet { if step == .done { settings.setupCompleted = true } }
    }

    let settings: AppSettings
    let translator: AppleTranslator
    let models: ModelManager
    let speechAssets: SpeechAssetManager
    /// The "Allow system audio recording" check.
    let audioAccess = SystemAudioAccessCheck()

    /// Closes the window and starts subtitles (the done step's button).
    @ObservationIgnored var startSubtitles: () -> Void = {}

    init(settings: AppSettings, translator: AppleTranslator, models: ModelManager, speechAssets: SpeechAssetManager) {
        self.settings = settings
        self.translator = translator
        self.models = models
        self.speechAssets = speechAssets
    }

    func next() {
        step = Step(rawValue: step.rawValue + 1) ?? .done
    }

    func back() {
        step = Step(rawValue: step.rawValue - 1) ?? .languages
    }

    // MARK: - Speech recognition

    /// `speechAssets` holds the state of the current spoken language (it is refreshed when the language changes).
    private var speechStateIsCurrent: Bool {
        speechAssets.languageCode == settings.source.recognitionCode
    }

    /// Apple Speech can transcribe the spoken language: it is a specific language (not "Detect automatically") and
    /// Apple has a model for it on this Mac. `nil` while that is being checked.
    var appleSpeechSupported: Bool? {
        if settings.source == .auto { return false }
        guard speechStateIsCurrent else { return nil }
        guard speechAssets.locale != nil else { return false }
        guard let status = speechAssets.status else { return nil }
        return status != .unsupported
    }

    var appleSpeechStatus: SpeechAssets.Status? {
        speechStateIsCurrent ? speechAssets.status : nil
    }

    /// The Whisper model the settings use.
    var whisperVariant: String { settings.modelVariant }

    var whisperStatus: ModelManager.Status { models.status(for: whisperVariant) }

    var whisperDownloaded: Bool {
        whisperStatus == .installed || whisperStatus == .inUse
    }

    /// The engine the settings would run is usable without a download (the speech step can be left).
    var speechRecognitionReady: Bool {
        if settings.transcriptionEngine == .speech, appleSpeechSupported == true {
            switch appleSpeechStatus {
            case .installed?, .notInstalled(onDevice: true)?: return true
            default: return false
            }
        }
        return whisperDownloaded
    }

    /// Uses Apple Speech and reserves its model for the spoken language (downloading it if macOS doesn't have it).
    func useAppleSpeech() {
        settings.transcriptionEngine = .speech
        if appleSpeechStatus != .installed { speechAssets.install() }
    }

    /// Uses Whisper; downloads its model if it isn't on disk yet.
    func useWhisper() {
        settings.transcriptionEngine = .whisper
        switch whisperStatus {
        case .notDownloaded, .incomplete: models.download(whisperVariant)
        case .downloading, .installed, .inUse: break
        }
    }

    func cancelWhisperDownload() {
        models.cancelDownload(whisperVariant)
    }
}
