import Foundation

/// Decides when the Whisper streaming loop transcribes its window again.
///
/// Every round re-transcribes the whole window since the last confirmed point, so rounds that come too often keep the
/// engine busy without changing the text. The cadence adapts to the load:
/// - with a fast engine (short inferences, short windows) a round runs after `minimumSeconds` of new audio, so the
///   first words of a sentence still appear quickly;
/// - when inferences get longer (long window, slower model, a busy Neural Engine), the required amount of new audio
///   grows with them (`loadFactor` × the previous inference time), up to `maximumSeconds`;
/// - when another pipeline shares the model and is waiting for it, the loop backs off to `maximumSeconds`.
///
/// Independently of the cadence, a pending sentence that has gone quiet long enough to be confirmed runs as soon as
/// `minimumSeconds` of new audio is there, and new audio without any voice does not trigger a round of its own while
/// the sentence is still open.
struct WhisperCadence: Equatable, Sendable {
    var minimumSeconds = 0.35
    var maximumSeconds = 1.0
    /// New audio per round relative to the previous inference time; 1.6 keeps the engine busy at most ~60% of the time.
    var loadFactor = 1.6

    /// Seconds of new audio to collect before the next round.
    func requiredNewAudio(lastInferenceSeconds: Double, contended: Bool) -> Double {
        if contended { return maximumSeconds }
        return min(maximumSeconds, max(minimumSeconds, lastInferenceSeconds * loadFactor))
    }

    /// What the loop sees when deciding whether to run a round.
    struct Input: Equatable, Sendable {
        /// Seconds of audio that arrived since the previous round.
        var newSeconds: Double
        /// Seconds of new audio this round needs (see `requiredNewAudio`).
        var requiredSeconds: Double
        /// Whether the new audio holds any voice (`EnergyVAD.hasVoice`).
        var newAudioHasVoice: Bool
        /// Trailing silence of the window (`EnergyVAD.trailingSilence`).
        var trailingSilence: Double
        /// Whether a partial sentence is waiting to be confirmed.
        var hasPending: Bool
        /// Trailing silence after which the pending sentence is confirmed.
        var finalizeSilence: Double
    }

    enum Decision: Equatable, Sendable {
        /// Transcribe the window now.
        case transcribe
        /// Wait for more audio.
        case wait
    }

    func decide(_ input: Input) -> Decision {
        guard input.newSeconds >= minimumSeconds else { return .wait }
        // The sentence has ended: confirm it without waiting for the cadence.
        if input.hasPending, input.trailingSilence >= input.finalizeSilence { return .transcribe }
        guard input.newSeconds >= input.requiredSeconds else { return .wait }
        // Only silence was added to an open sentence: the text would not change. Wait until either speech resumes
        // or the silence is long enough to confirm the sentence.
        if input.hasPending, !input.newAudioHasVoice { return .wait }
        return .transcribe
    }
}
