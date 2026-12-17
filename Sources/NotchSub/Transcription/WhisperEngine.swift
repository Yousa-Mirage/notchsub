import Foundation
import os
import WhisperKit

/// WhisperKit wrapper: downloads and loads the model and transcribes audio chunks.
///
/// Several pipelines may share one engine (system audio and the microphone "me" channel). `WhisperKit` is not
/// documented as thread-safe (each call mutates the shared `progress` object, and the Core ML models are shared),
/// so `transcribe` calls are serialized first-come, first-served through `gate`.
///
/// `load`/`unload` run on the engine factory's task while `transcribe` and `loadedVariant` are used from the
/// transcription tasks, so the loaded model and its variant are kept together under `model`'s lock.
final class WhisperEngine: @unchecked Sendable {
    /// Recorded as `MeetingSession.asrEngine`.
    static let engineID = "whisper"

    private struct Model {
        var whisper: WhisperKit?
        var variant: String?
    }

    private let model = OSAllocatedUnfairLock(uncheckedState: Model())
    private let gate = TranscriptionGate()

    /// The variant of the loaded model; `nil` while none is loaded.
    var loadedVariant: String? { model.withLockUnchecked { $0.variant } }

    /// Inference timing statistics, used by `--selftest` to compute the real-time factor and engine utilization.
    struct Stats: Sendable {
        var calls = 0
        /// Total duration of audio fed to the model (the sliding window counts the same audio repeatedly).
        var audioSeconds: Double = 0
        var computeSeconds: Double = 0
    }

    private let statsLock = NSLock()
    private var _stats = Stats()
    var stats: Stats { statsLock.withLock { _stats } }
    func resetStats() { statsLock.withLock { _stats = Stats() } }

    /// `transcribe` calls currently waiting for the gate or running. A pipeline whose own call has returned sees a
    /// non-zero value only when another pipeline wants the model, and can back off (see `WhisperCadence`).
    var activeTranscriptions: Int { statsLock.withLock { _activeTranscriptions } }
    private var _activeTranscriptions = 0

    /// - Parameter endpoint: Hugging Face download source (may be a mirror), used to download the model when it is not available locally.
    func load(
        variant: String,
        endpoint: String = ModelHub.defaultEndpoint,
        onState: @escaping @Sendable (EngineState) -> Void
    ) async {
        setModel(Model())
        do {
            let folder: URL
            let storage = ModelStorage.standard
            // Previously downloaded model folder (used without touching the network so the app can start offline).
            // The rule is shared with model management via `ModelStorage`: an incomplete model left by an interrupted download does not count.
            if let local = storage.completeFolder(for: variant) {
                folder = local
                // With a mirror, WhisperKit downloading the tokenizer itself would bypass the mirror, so first put it into the model folder via the mirror.
                if endpoint != ModelHub.defaultEndpoint {
                    await ModelHub.prefetchTokenizer(into: local, variant: variant, endpoint: endpoint)
                }
            } else {
                onState(.downloading(0))
                folder = try await ModelHub.download(variant: variant, storage: storage, endpoint: endpoint) { progress in
                    onState(.downloading(progress.fractionCompleted))
                }
            }
            onState(.loading)
            let config = WhisperKitConfig(
                modelFolder: folder.path,
                verbose: false,
                logLevel: .error,
                prewarm: true,
                load: true,
                download: false
            )
            let whisper = try await WhisperKit(config)
            setModel(Model(whisper: whisper, variant: variant))
            onState(.ready)
        } catch {
            onState(.failed(error.localizedDescription))
        }
    }

    /// Releases the model (e.g. when Apple Speech takes over). A transcription already running keeps its reference until it returns.
    func unload() {
        setModel(Model())
    }

    private func setModel(_ new: Model) {
        // The replaced model is released after the lock is given up: freeing Core ML models takes a moment.
        let old = model.withLockUnchecked { current in
            defer { current = new }
            return current
        }
        _ = old
    }

    struct Output {
        var segments: [TranscriptionSegment]
        var language: String?
        /// Time spent running the model.
        var computeSeconds: Double = 0
        /// Time spent waiting for another pipeline's inference to finish.
        var waitSeconds: Double = 0
    }

    /// - Parameter language: Whisper language code; if `nil`, the language is auto-detected.
    func transcribe(_ samples: [Float], language: String?) async throws -> Output {
        guard let whisper = model.withLockUnchecked({ $0.whisper }) else { return Output(segments: [], language: nil) }
        let options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: language,
            temperature: 0,
            temperatureFallbackCount: 2,
            usePrefillPrompt: true,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            wordTimestamps: false,
            suppressBlank: true,
            compressionRatioThreshold: 2.4,
            logProbThreshold: -1.0,
            noSpeechThreshold: 0.6
        )
        statsLock.withLock { _activeTranscriptions += 1 }
        defer { statsLock.withLock { _activeTranscriptions -= 1 } }
        let clock = ContinuousClock()
        let requested = clock.now
        // One inference at a time: a second pipeline waits here for the current call to finish.
        try await gate.acquire()
        let began = clock.now
        let results: [TranscriptionResult]
        do {
            results = try await whisper.transcribe(audioArray: samples, decodeOptions: options)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        let elapsed = began.duration(to: clock.now)
        statsLock.withLock {
            _stats.calls += 1
            _stats.audioSeconds += Double(samples.count) / SystemAudioCapture.targetSampleRate
            _stats.computeSeconds += elapsed.seconds
        }
        return Output(
            segments: results.flatMap(\.segments),
            language: results.first?.language,
            computeSeconds: elapsed.seconds,
            waitSeconds: requested.duration(to: began).seconds
        )
    }
}
