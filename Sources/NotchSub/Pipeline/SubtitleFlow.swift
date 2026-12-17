import Foundation

/// The system channel from transcription to the notch: runs the engine, shows its partial result (with an Apple
/// translation) and turns confirmed segments into subtitle lines, which are recorded and translated. Flagged
/// segments (suspected hallucinations etc.) are recorded but neither shown nor translated.
@MainActor
final class SubtitleFlow {
    private let store: SubtitleStore
    private let recorder: MeetingRecorder?
    private let translation: TranslationCoordinator
    private var transcriptionTask: Task<Void, Never>?
    /// Current partial result (with timestamps); saved as the last sentence when listening stops.
    private var partialSegment: TranscriptSegment?
    /// Called with every confirmed segment before it is handled (the microphone channel checks its own lines for echo).
    var onConfirmed: ((TranscriptSegment) -> Void)?

    init(store: SubtitleStore, recorder: MeetingRecorder?, translation: TranslationCoordinator) {
        self.store = store
        self.recorder = recorder
        self.translation = translation
    }

    /// Runs `engine` on its buffer until `stop()`, replacing the previous run.
    func start(_ engine: any TranscriptionEngine, language: String?) {
        transcriptionTask?.cancel()
        let events = TranscriptionEvents(
            partial: { [weak self] segment in
                Task { @MainActor in self?.updatePartial(segment) }
            },
            confirmed: { [weak self] segment in
                Task { @MainActor in self?.confirm(segment) }
            },
            error: { [weak self] message in
                Task { @MainActor in self?.store.post(message, from: .transcription) }
            }
        )
        transcriptionTask = Task.detached(priority: .userInitiated) {
            await engine.run(language: language, events: events)
        }
    }

    func stop() {
        transcriptionTask?.cancel()
        transcriptionTask = nil
    }

    /// Moves the half-finished text on screen to a final line.
    func finishPartial() {
        if let partial = partialSegment {
            confirm(partial)
        }
        clearPartial()
    }

    // MARK: - Segments

    func updatePartial(_ segment: TranscriptSegment?) {
        // A flagged partial result is not shown (it is still saved as the last sentence when listening stops).
        let visible = segment?.flags.isEmpty ?? true
        let text = visible ? segment?.text ?? "" : ""
        let language = segment?.language
        guard store.isCapturing || text.isEmpty else { return }
        partialSegment = segment
        store.partialOriginal = text
        guard !text.isEmpty else {
            store.partialTranslation = nil
            return
        }
        let needs = translation.partialNeedsTranslation(detectedLanguage: language)
        store.partialNeedsTranslation = needs
        guard needs else { return }
        translation.translatePartial(text) { [weak store] translation in
            guard let store, !store.partialOriginal.isEmpty, let translation else { return }
            store.partialTranslation = translation
        }
    }

    func confirm(_ segment: TranscriptSegment) {
        onConfirmed?(segment)
        guard segment.flags.isEmpty else {
            // Suspected hallucination etc.: only save, neither show nor translate.
            recorder?.record(segment)
            if partialSegment?.text == segment.text { clearPartial() }
            return
        }
        let text = segment.text
        let needs = translation.lineNeedsTranslation(detectedLanguage: segment.language)
        var line = SubtitleLine(original: text, translation: nil, needsTranslation: needs)
        // If the partial translation belongs to the same text, show it until the final translation arrives.
        if needs, store.partialOriginal == text { line.translation = store.partialTranslation }
        store.appendConfirmed(line)
        if store.partialOriginal == text { clearPartial() }
        let id = line.id
        let segmentId = recorder?.record(segment, id: id)
        guard needs else { return }
        translation.translate(text, lineID: id, segmentId: segmentId)
    }

    private func clearPartial() {
        partialSegment = nil
        store.clearPartial()
    }
}
