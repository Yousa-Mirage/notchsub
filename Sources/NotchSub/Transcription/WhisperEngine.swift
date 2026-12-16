import Foundation
import WhisperKit

enum EngineState: Equatable {
    case idle
    case downloading(Double)
    case loading
    case ready
    case failed(String)
}

/// WhisperKit wrapper: downloads and loads the model and transcribes audio chunks.
final class WhisperEngine: @unchecked Sendable {
    private var whisper: WhisperKit?
    private(set) var loadedVariant: String?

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

    static let modelsBase: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NotchSub", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    /// - Parameter endpoint: Hugging Face download source (may be a mirror), used to download the model when it is not available locally.
    func load(
        variant: String,
        endpoint: String = ModelHub.defaultEndpoint,
        onState: @escaping @Sendable (EngineState) -> Void
    ) async {
        whisper = nil
        loadedVariant = nil
        do {
            let folder: URL
            let storage = ModelStorage(base: Self.modelsBase)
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
            whisper = try await WhisperKit(config)
            loadedVariant = variant
            onState(.ready)
        } catch {
            onState(.failed(error.localizedDescription))
        }
    }

    struct Output {
        var segments: [TranscriptionSegment]
        var language: String?
    }

    /// - Parameter language: Whisper language code; if `nil`, the language is auto-detected.
    func transcribe(_ samples: [Float], language: String?) async throws -> Output {
        guard let whisper else { return Output(segments: [], language: nil) }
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
        let clock = ContinuousClock()
        let began = clock.now
        let results = try await whisper.transcribe(audioArray: samples, decodeOptions: options)
        let elapsed = began.duration(to: clock.now)
        statsLock.withLock {
            _stats.calls += 1
            _stats.audioSeconds += Double(samples.count) / SystemAudioCapture.targetSampleRate
            _stats.computeSeconds += Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18
        }
        return Output(
            segments: results.flatMap(\.segments),
            language: results.first?.language
        )
    }
}
