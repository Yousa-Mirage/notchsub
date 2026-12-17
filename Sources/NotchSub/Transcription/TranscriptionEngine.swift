import Foundation

/// Preparation state of the transcription engine (model download and load), shown in the notch and in Settings.
enum EngineState: Equatable {
    case idle
    case downloading(Double)
    case loading
    case ready
    case failed(String)
}

/// A confirmed sentence. `start`/`end` are absolute times (seconds) counted from the creation of this `SampleBuffer`.
struct TranscriptSegment: Sendable, Equatable {
    var text: String
    var language: String?
    var start: TimeInterval
    var end: TimeInterval
    /// Flagged segments (suspected hallucination, low confidence, etc.) are not shown in the subtitles but are saved as usual.
    var flags: SegmentFlags = []
}

/// Callbacks of a streaming transcription run, called from the engine's task.
struct TranscriptionEvents: Sendable {
    /// Partial result (may still change); `nil` clears it.
    var partial: @Sendable (_ segment: TranscriptSegment?) -> Void
    var confirmed: @Sendable (_ segment: TranscriptSegment) -> Void
    var error: @Sendable (_ message: String) -> Void
}

/// A streaming speech-to-text pipeline. It reads 16 kHz mono audio from the `SampleBuffer` it was created with
/// until its task is cancelled, and reports partial and confirmed segments whose timestamps are absolute
/// (seconds since that buffer was created, see `TranscriptSegment`).
protocol TranscriptionEngine: AnyObject, Sendable {
    /// Recorded as `MeetingSession.asrEngine`, e.g. "whisper".
    var engineID: String { get }
    /// Recorded as `MeetingSession.asrModel`: the Whisper variant or the Apple Speech locale; `nil` if unknown.
    var modelID: String? { get }
    func run(language: String?, events: TranscriptionEvents) async
}

extension TranscriptionEngine {
    var modelID: String? { nil }
}
