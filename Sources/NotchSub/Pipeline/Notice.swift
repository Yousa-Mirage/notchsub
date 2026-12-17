import Foundation

/// Who reported a problem shown in the notch. Each source owns its notice: it posts it, and only it clears it.
enum NoticeSource: CaseIterable, Sendable {
    /// The meeting records database couldn't be opened (for the whole run).
    case database
    /// Writing the meeting record or its audio archive failed.
    case recording
    /// The system audio capture couldn't start.
    case capture
    /// The system audio capture stalled while another app plays.
    case captureSilence
    /// Only digital silence arrives although another app plays: the System Audio Recording permission is probably off.
    case capturePermission
    /// The system channel's transcription engine reported an error.
    case transcription
    /// Listening couldn't start: the speech recognition model isn't downloaded or installed.
    case engine
    /// The microphone ("me") channel: permission, capture or transcription.
    case microphone
    /// The LLM translation can't be used with its current configuration (until the configuration changes).
    case llmConfiguration

    /// Transient notices are about one listening run and are withdrawn when listening starts again; the others
    /// stay until their source clears them.
    var isTransient: Bool {
        switch self {
        case .database, .llmConfiguration: false
        case .recording, .capture, .captureSilence, .capturePermission, .transcription, .engine, .microphone: true
        }
    }
}

enum NoticeSeverity: Int, Comparable, Sendable {
    /// Something is being worked around (e.g. the capture is being rebuilt).
    case warning
    /// Something doesn't work.
    case error

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Something the user can do about a notice, shown as a button next to it. The app performs it
/// (`AppDelegate.perform(_:)`), so the pipeline that posts the notice needs no UI.
enum NoticeAction: Equatable, Sendable {
    /// System Settings → Privacy & Security → Screen & System Audio Recording.
    case openSystemAudioSettings
    /// System Settings → Privacy & Security → Microphone.
    case openMicrophoneSettings
    /// The welcome window's speech recognition step (download a Whisper model or install Apple Speech).
    case setUpSpeechRecognition

    /// The button title.
    var title: String {
        switch self {
        case .openSystemAudioSettings, .openMicrophoneSettings: String(localized: "Open System Settings")
        case .setUpSpeechRecognition: String(localized: "Set Up Speech Recognition…")
        }
    }
}

struct Notice: Equatable, Sendable {
    var source: NoticeSource
    var message: String
    var severity: NoticeSeverity
    /// Order of posting; among notices of the same severity the latest one is shown.
    var serial: Int
    /// What the user can do about it; `nil` when there is nothing to offer.
    var action: NoticeAction? = nil
}

/// The LLM translation as the notch shows it.
enum LLMTranslationStatus: Equatable, Sendable {
    /// Apple Translation translates confirmed sentences.
    case off
    case active(LLMProfile)
    /// The service is failing: Apple Translation is used until it answers again.
    case paused(LLMProfile, LLMCircuitBreaker.PauseReason)
    /// Stopped by a configuration problem: Apple Translation is used until the LLM settings change.
    case suspended(LLMProfile)
    /// Shortly after the service answered again; then `active`.
    case resumed(LLMProfile)

    var profile: LLMProfile? {
        switch self {
        case .off: nil
        case let .active(profile), let .paused(profile, _), let .suspended(profile), let .resumed(profile): profile
        }
    }
}
