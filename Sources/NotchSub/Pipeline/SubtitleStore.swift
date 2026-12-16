import Foundation
import Observation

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
    /// Audio is actually being captured.
    var isCapturing = false
    var level: Float = 0
    var errorMessage: String?
    /// Current LLM translation service; `nil` when using Apple translation. Used to show the "text will be sent over the network" notice.
    var llmProfile: LLMProfile?
    /// Set while LLM translation is paused and Apple Translation is used instead: why, for the status line.
    var llmPauseReason: String?
    /// Briefly set after LLM translation resumes.
    var llmResumed = false
    /// The microphone channel is on while the Mac plays through its built-in speakers: suggest headphones.
    var speakerEchoHint = false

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
