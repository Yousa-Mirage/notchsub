import Foundation
import Observation

/// Where the meeting stands.
enum ListeningPhase: Equatable, Sendable {
    /// No meeting is open.
    case idle
    /// Listening (or about to: the engine may still be loading).
    case listening
    /// The meeting is open but not listening.
    case paused
}

struct SubtitleLine: Identifiable, Equatable {
    let id = UUID()
    var original: String
    var translation: String?
    /// No translation is shown if the spoken language is the same as the target language.
    var needsTranslation: Bool
    /// `.me` lines come from the microphone; the notch shows them only with "Also show my speech".
    var channel: SegmentChannel = .remote
}

@MainActor
@Observable
final class SubtitleStore {
    var lines: [SubtitleLine] = []
    var partialOriginal = ""
    var partialTranslation: String?
    var partialNeedsTranslation = true

    var engineState: EngineState = .idle
    /// Set when Apple Speech is selected but Whisper runs instead.
    var transcriptionFallback: TranscriptionFallback?
    /// The user wants to listen (starts once the model is ready, if it is not yet).
    var wantsListening = false
    /// The meeting is paused: not listening, but the session stays open and listening can resume.
    var isPaused = false
    /// Audio is actually being captured.
    var isCapturing = false
    var level: Float = 0
    /// Problems to show, one per source (see `primaryNotice`).
    private(set) var notices: [NoticeSource: Notice] = [:]
    @ObservationIgnored private var noticeSerial = 0
    /// The LLM translation service and whether it is paused; `.off` when Apple Translation is used.
    var llmTranslation: LLMTranslationStatus = .off
    /// The microphone channel is on while the Mac plays through its built-in speakers: suggest headphones.
    var speakerEchoHint = false

    /// Idle (no meeting), listening, or paused (see `ListeningController`).
    var phase: ListeningPhase {
        if wantsListening { return .listening }
        return isPaused ? .paused : .idle
    }

    // MARK: - Notices

    /// Shows `message` for `source`, replacing that source's previous notice.
    func post(_ message: String, from source: NoticeSource, severity: NoticeSeverity = .error, action: NoticeAction? = nil) {
        noticeSerial += 1
        notices[source] = Notice(source: source, message: message, severity: severity, serial: noticeSerial, action: action)
    }

    /// Withdraws `source`'s notice, if any.
    func clear(_ source: NoticeSource) {
        if notices[source] != nil { notices[source] = nil }
    }

    /// Withdraws the notices about the previous listening run (`NoticeSource.isTransient`).
    func clearTransientNotices() {
        for source in NoticeSource.allCases where source.isTransient { clear(source) }
    }

    /// The notice the notch shows: the most severe, and among those the latest.
    var primaryNotice: Notice? {
        notices.values.max { ($0.severity, $0.serial) < ($1.severity, $1.serial) }
    }

    // MARK: - Lines

    func appendConfirmed(_ line: SubtitleLine) {
        lines.append(line)
        if lines.count > 60 { lines.removeFirst(lines.count - 60) }
    }

    func setTranslation(_ translation: String, for id: UUID) {
        guard let index = lines.firstIndex(where: { $0.id == id }) else { return }
        lines[index].translation = translation
    }

    /// Removes a line that turned out not to be shown (e.g. a "me" line flagged as echo afterwards).
    func removeLine(_ id: UUID) {
        lines.removeAll { $0.id == id }
    }

    func clearPartial() {
        partialOriginal = ""
        partialTranslation = nil
    }

    func clearAll() {
        lines.removeAll()
        clearPartial()
    }
}
