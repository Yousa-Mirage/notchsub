import AVFoundation
import CoreMedia
import Foundation
import Speech

/// Streaming transcription with Apple's `SpeechTranscriber` + `SpeechAnalyzer` (macOS 26).
///
/// New samples are taken from the `SampleBuffer`, converted to the analyzer's format and fed through an
/// `AsyncStream<AnalyzerInput>`. Volatile results become partial segments and final results confirmed ones.
/// Forwarded samples are dropped from the buffer, so this engine needs a buffer of its own.
///
/// There is no automatic language detection: the engine is created for one locale (see `TranscriptionEngineFactory`).
final class SpeechAnalyzerEngine: TranscriptionEngine {
    /// Recorded as `MeetingSession.asrEngine`.
    static let engineID = "speech"

    var engineID: String { Self.engineID }
    /// Recorded as `MeetingSession.asrModel`, e.g. "en-US".
    var modelID: String? { locale.identifier(.bcp47) }

    let locale: Locale
    private let buffer: SampleBuffer
    private let sampleRate = SystemAudioCapture.targetSampleRate

    init(locale: Locale, buffer: SampleBuffer) {
        self.locale = locale
        self.buffer = buffer
    }

    func run(language: String?, events: TranscriptionEvents) async {
        let transcriber = SpeechAssets.module(for: locale)
        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
        )
        let converter: AnalyzerAudioConverter
        do {
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
                throw AnalyzerAudioConverter.ConversionError.noFormat
            }
            converter = try AnalyzerAudioConverter(sampleRate: sampleRate, to: format)
            try await analyzer.prepareToAnalyze(in: format)
        } catch {
            if !Task.isCancelled {
                events.error(String(localized: "Apple Speech couldn’t start: \(error.localizedDescription)"))
            }
            return
        }

        // The analyzer's timeline starts at the first sample this run forwards.
        let (pending, total) = buffer.snapshot()
        let origin = total - pending.count
        let timeline = SpeechTimeline(originSeconds: Double(origin) / sampleRate)
        let segmentLanguage = language ?? locale.language.languageCode?.identifier
        let (inputs, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)

        do {
            try await analyzer.start(inputSequence: inputs)
        } catch {
            if !Task.isCancelled {
                events.error(String(localized: "Apple Speech couldn’t start: \(error.localizedDescription)"))
            }
            return
        }

        let buffer = buffer
        let sampleRate = sampleRate
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await Self.feed(from: buffer, origin: origin, sampleRate: sampleRate, converter: converter, into: continuation, events: events)
                }
                group.addTask {
                    var mapper = SpeechResultMapper(timeline: timeline, language: segmentLanguage)
                    do {
                        for try await result in transcriber.results {
                            for output in mapper.handle(SpeechResultMapper.Result(result)) {
                                switch output {
                                case let .partial(segment): events.partial(segment)
                                case let .confirmed(segment): events.confirmed(segment)
                                }
                            }
                        }
                    } catch {
                        if !Task.isCancelled {
                            events.error(String(localized: "Apple Speech stopped: \(error.localizedDescription)"))
                        }
                    }
                }
            }
        } onCancel: {
            continuation.finish()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    /// Forwards new samples from the buffer to the analyzer until the task is cancelled.
    private static func feed(
        from buffer: SampleBuffer,
        origin: Int,
        sampleRate: Double,
        converter: AnalyzerAudioConverter,
        into continuation: AsyncStream<AnalyzerInput>.Continuation,
        events: TranscriptionEvents
    ) async {
        // Absolute index (see `SampleBuffer.totalCount()`) of the next sample to forward.
        var next = origin
        let batchSamples = Int(sampleRate * 0.05)
        while !Task.isCancelled {
            guard buffer.totalCount() > next else {
                // Sleep until ~50 ms of audio has arrived instead of polling every 50 ms: capture callbacks come about
                // every 10 ms, and this keeps the batches the analyzer used to get while nothing runs without audio.
                await buffer.waitUntilTotal(reaches: next + batchSamples)
                continue
            }
            let (samples, total) = buffer.snapshot()
            buffer.dropFirst(samples.count)
            guard let chunk = SpeechFeedChunk(samples: samples, total: total, next: next, origin: origin) else { continue }
            next = total
            do {
                let pcm = try converter.convert(Array(samples[chunk.range]))
                // Contiguous audio needs no start time; after a gap (samples the buffer dropped) the analyzer is told where it resumes.
                let start = chunk.gapBefore ? CMTime(value: CMTimeValue(chunk.startOffset), timescale: CMTimeScale(sampleRate)) : nil
                continuation.yield(AnalyzerInput(buffer: pcm, bufferStartTime: start))
            } catch {
                events.error(String(localized: "Apple Speech couldn’t convert the audio: \(error.localizedDescription)"))
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        continuation.finish()
    }
}

// MARK: - Timeline

/// Converts analyzer times (counted from the first forwarded sample) to the absolute buffer timeline.
struct SpeechTimeline: Equatable {
    /// Absolute time (seconds since the buffer was created) of the analyzer's time zero.
    var originSeconds: TimeInterval

    func absolute(_ seconds: Double) -> TimeInterval { originSeconds + seconds }
}

/// The part of a buffer snapshot that has not been forwarded yet.
struct SpeechFeedChunk: Equatable {
    /// Indices into the snapshot's samples.
    var range: Range<Int>
    /// Offset of the first new sample from the analyzer's time zero, in samples.
    var startOffset: Int
    /// The buffer discarded samples that were never forwarded.
    var gapBefore: Bool

    /// - Parameters:
    ///   - samples/total: A `SampleBuffer.snapshot()`; the samples cover absolute indices `total - samples.count ..< total`.
    ///   - next: Absolute index of the next sample to forward.
    ///   - origin: Absolute index of the analyzer's time zero.
    /// - Returns: `nil` if there is nothing new.
    init?(samples: [Float], total: Int, next: Int, origin: Int) {
        let first = total - samples.count
        let start = max(next, first)
        guard start < total else { return nil }
        range = (start - first) ..< samples.count
        startOffset = start - origin
        gapBefore = start > next
    }
}

// MARK: - Result mapping

/// Turns `SpeechTranscriber` results into partial and confirmed segments.
///
/// A volatile result is the current guess for the audio not yet finalized; a final result replaces the volatile
/// text for its range. After a final result the partial text is cleared, unless the latest volatile result lies
/// entirely after the finalized range (then it is still the current partial).
struct SpeechResultMapper {
    /// The parts of a `SpeechTranscriber.Result` the mapping needs (times relative to the analyzer's time zero).
    struct Result: Equatable {
        var text: String
        /// From the `audioTimeRange` attributes of the text runs; falls back to the result's range.
        var start: Double
        var end: Double
        var isFinal: Bool
    }

    enum Output: Equatable {
        case partial(TranscriptSegment?)
        case confirmed(TranscriptSegment)
    }

    let timeline: SpeechTimeline
    let language: String?
    private var volatile: Result?

    init(timeline: SpeechTimeline, language: String?) {
        self.timeline = timeline
        self.language = language
    }

    mutating func handle(_ result: Result) -> [Output] {
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.isFinal else {
            guard !text.isEmpty else {
                let hadPartial = volatile != nil
                volatile = nil
                return hadPartial ? [.partial(nil)] : []
            }
            volatile = result
            return [.partial(segment(result, text: text))]
        }

        var outputs: [Output] = []
        if !text.isEmpty { outputs.append(.confirmed(segment(result, text: text))) }
        if let volatile, volatile.start >= result.end - 0.01 {
            // The pending guess belongs to later audio and is still current.
            outputs.append(.partial(segment(volatile, text: volatile.text.trimmingCharacters(in: .whitespacesAndNewlines))))
        } else {
            volatile = nil
            outputs.append(.partial(nil))
        }
        return outputs
    }

    private func segment(_ result: Result, text: String) -> TranscriptSegment {
        TranscriptSegment(
            text: text,
            language: language,
            start: timeline.absolute(result.start),
            end: timeline.absolute(max(result.end, result.start))
        )
    }
}

extension SpeechResultMapper.Result {
    init(_ result: SpeechTranscriber.Result) {
        var start: CMTime?
        var end: CMTime?
        for run in result.text.runs {
            guard let range = run[AttributeScopes.SpeechAttributes.TimeRangeAttribute.self], range.isValid else { continue }
            if start == nil || range.start < start! { start = range.start }
            if end == nil || range.end > end! { end = range.end }
        }
        self.init(
            text: String(result.text.characters),
            start: (start ?? result.range.start).seconds,
            end: (end ?? result.range.end).seconds,
            isFinal: result.isFinal
        )
    }
}

// MARK: - Audio conversion

/// Converts 16 kHz Float32 mono samples into PCM buffers in the analyzer's format (16 kHz Int16 mono on macOS 26/27).
final class AnalyzerAudioConverter: @unchecked Sendable {
    enum ConversionError: LocalizedError {
        case noFormat
        case unsupportedFormat
        case failed

        var errorDescription: String? {
            switch self {
            case .noFormat: String(localized: "No audio format is available for this speech model.")
            case .unsupportedFormat: String(localized: "The speech model’s audio format isn’t supported.")
            case .failed: String(localized: "The audio couldn’t be converted.")
            }
        }
    }

    let sourceFormat: AVAudioFormat
    let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter?

    init(sampleRate: Double, to targetFormat: AVAudioFormat) throws {
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw ConversionError.unsupportedFormat
        }
        sourceFormat = source
        self.targetFormat = targetFormat
        if targetFormat == source {
            converter = nil
        } else {
            guard let converter = AVAudioConverter(from: source, to: targetFormat) else { throw ConversionError.unsupportedFormat }
            self.converter = converter
        }
    }

    func convert(_ samples: [Float]) throws -> AVAudioPCMBuffer {
        guard let input = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            throw ConversionError.failed
        }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            input.floatChannelData![0].update(from: source.baseAddress!, count: samples.count)
        }
        guard let converter else { return input }

        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(samples.count) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            throw ConversionError.failed
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if let error { throw error }
        guard status != .error else { throw ConversionError.failed }
        return output
    }
}
