import Foundation
import WhisperKit

/// Development tool: `NotchSub --selftest <audio file> [options]`
///
/// Feeds the audio file into streaming transcription at real-time speed, prints tentative (~) and confirmed (✓) results, and finally outputs latency and inference statistics.
/// Bypasses the speakers and needs no recording permission.
enum SelfTest {
    struct Options {
        var path: String
        var variant = ModelOption.default.variant
        /// Apple Speech falls back to Whisper for `--lang auto` or an unsupported language, like the app does.
        var engine: TranscriptionEngineKind = .whisper
        /// Whisper language code; `nil` means auto-detect.
        var language: String? = "en"
        /// Feed speed multiplier. 1 is real time; above 1 allows a quick trial run, but the latency numbers no longer reflect reality.
        var speed: Double = 1
        var outPath: String?
        /// Write results into this SQLite database (to verify the persistence flow).
        var databasePath: String?

        static let usage = """
        Usage: NotchSub --selftest <audio file> [options]
          --engine <engine>    whisper or speech (Apple SpeechTranscriber), default whisper
          --model <variant>    Whisper model variant, default \(ModelOption.default.variant)
          --lang <code|auto>   spoken language, default en; auto detects it
          --speed <factor>     feed speed, default 1 (real time)
          --out <file.tsv>     write every sentence to a TSV file
          --db <file.sqlite>   save the session and its sentences in this database
        Old form, still accepted: NotchSub --selftest <audio file> <model variant>
        """

        /// Parses the arguments after `--selftest`.
        static func parse(_ args: [String]) -> Options? {
            guard let path = args.first, !path.hasPrefix("--") else { return nil }
            var options = Options(path: path)
            var rest = args.dropFirst()
            // Old form: the second positional argument is the model variant.
            if let first = rest.first, !first.hasPrefix("--") {
                options.variant = first
                rest = rest.dropFirst()
            }
            while let flag = rest.popFirst() {
                guard let value = rest.popFirst() else { return nil }
                switch flag {
                case "--model": options.variant = value
                case "--engine":
                    guard let engine = TranscriptionEngineKind(rawValue: value) else { return nil }
                    options.engine = engine
                case "--lang": options.language = value == "auto" ? nil : value
                case "--speed":
                    guard let speed = Double(value), speed > 0 else { return nil }
                    options.speed = speed
                case "--out": options.outPath = value
                case "--db": options.databasePath = value
                default: return nil
                }
            }
            return options
        }
    }

    private struct Record {
        var segment: TranscriptSegment
        /// Confirmation time (seconds) measured from when audio feeding started.
        var confirmedAt: Double
    }

    private final class RecordLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Record] = []
        func append(_ record: Record) { lock.withLock { items.append(record) } }
        var records: [Record] { lock.withLock { items } }
    }

    static func run(_ options: Options) async {
        let factory = TranscriptionEngineFactory()
        let engine = factory.whisper
        let clock = ContinuousClock()
        let request = TranscriptionEngineFactory.Request(
            preference: options.engine, language: options.language, whisperVariant: options.variant
        )
        let plan = await factory.plan(for: request)
        print("[plan]", plan)
        if let fallback = plan.fallback { print("[plan]", fallback.message) }
        let buffer = SampleBuffer()
        let loadStart = clock.now
        // Share the download endpoint (mirror) from the app's settings.
        let endpoint = ModelHub.endpoint(from: AppSettings.snapshot().modelEndpoint)
        let transcriber: any TranscriptionEngine
        do {
            transcriber = try await factory.makeEngine(for: plan, buffer: buffer, endpoint: endpoint) { state in print("[engine]", state) }
        } catch {
            print("Couldn’t prepare the engine: \(error.localizedDescription)")
            return
        }
        let loadSeconds = loadStart.duration(to: clock.now).seconds
        print(String(format: "[load] %.1f s", loadSeconds))
        let modelName = transcriber.modelID ?? "?"

        guard let samples = try? AudioProcessor.loadAudioAsFloatArray(fromPath: options.path) else {
            print("Couldn’t read the audio file: \(options.path)")
            return
        }
        let sampleRate = SystemAudioCapture.targetSampleRate
        let audioSeconds = Double(samples.count) / sampleRate
        let chunk = 1600 // 100 ms
        let chunkSeconds = Double(chunk) / sampleRate
        let speed = options.speed

        let recorder: MeetingRecorder?
        if let databasePath = options.databasePath {
            do {
                let url = URL(fileURLWithPath: databasePath)
                recorder = MeetingRecorder(
                    database: try AppDatabase.openOnDisk(at: url),
                    audioDirectory: url.deletingLastPathComponent().appendingPathComponent("sessions", isDirectory: true)
                )
            } catch {
                print("Couldn’t open the database \(databasePath): \(error.localizedDescription)")
                return
            }
            recorder?.onError = { print("Database error:", $0) }
            recorder?.begin(
                originSeconds: 0, sourceLanguage: options.language, targetLanguage: nil,
                asrEngine: transcriber.engineID, asrModel: transcriber.modelID, archiveAudio: true
            )
        } else {
            recorder = nil
        }

        let log = RecordLog()
        let t0 = clock.now
        let elapsed: @Sendable () -> Double = { t0.duration(to: clock.now).seconds }
        let events = TranscriptionEvents(
            partial: { segment in
                guard let segment else { return }
                print(String(format: "%7.2f ~ ", elapsed()) + segment.text)
            },
            confirmed: { segment in
                let now = elapsed()
                log.append(Record(segment: segment, confirmedAt: now))
                recorder?.record(segment)
                let mark = segment.flags.isEmpty ? "✓" : "⚑"
                print(String(format: "%7.2f \(mark) ", now) + "[\(segment.language ?? "?")] \(segment.text)")
            },
            error: { print("Error:", $0) }
        )

        engine.resetStats()
        let language = options.language
        let task = Task.detached { await transcriber.run(language: language, events: events) }

        // Simulate live capture: each audio chunk enters the buffer only after it has "finished playing". Pad with 2 seconds of silence at the end so the last sentence wraps up normally.
        let silence = [Float](repeating: 0, count: Int(2 * sampleRate))
        let stream = samples + silence
        var fed = 0
        while fed < stream.count {
            let next = min(fed + chunk, stream.count)
            try? await clock.sleep(until: t0.advanced(by: .seconds(Double(next) / sampleRate / speed)))
            let piece = Array(stream[fed ..< next])
            buffer.append(piece)
            recorder?.appendAudio(piece)
            fed = next
        }
        try? await Task.sleep(for: .seconds(3))
        task.cancel()
        await task.value
        let runSeconds = elapsed()
        recorder?.end()
        await recorder?.flush()

        // Time the end-of-sentence audio reaches the buffer → confirmation time
        let records = log.records
        let latencies = records.map { record -> Double in
            let end = min(max(record.segment.end, 0), audioSeconds)
            let arrived = (end / chunkSeconds).rounded(.up) * chunkSeconds / speed
            return record.confirmedAt - arrived
        }
        let stats = engine.stats

        print("\n—— Results ——")
        print("Engine: \(transcriber.engineID), model: \(modelName), loaded in \(format(loadSeconds)) s")
        print("Audio: \(format(audioSeconds)) s, fed at \(format(speed))×, language \(language ?? "auto"), \(records.count) sentences confirmed")
        if !latencies.isEmpty {
            let sorted = latencies.sorted()
            let mean = sorted.reduce(0, +) / Double(sorted.count)
            print("Confirmation latency (end of sentence audio arrives → confirmed): mean \(format(mean)) s, median \(format(percentile(sorted, 0.5))), P90 \(format(percentile(sorted, 0.9))), max \(format(sorted.last!))")
        }
        if stats.calls > 0 {
            print("Inference: \(stats.calls) calls, \(format(stats.computeSeconds / Double(stats.calls))) s each on average, \(format(stats.audioSeconds)) s of window audio in total")
            print("Engine utilization: \(format(stats.computeSeconds / runSeconds * 100, digits: 0))% (inference time / run time)")
            print("Real-time factor: \(format(stats.computeSeconds / audioSeconds)) (inference time / audio duration, lower is better)")
        }

        if let outPath = options.outPath {
            var lines = ["index\tstart\tend\tconfirmed_at\tlatency\tlanguage\ttext"]
            for (index, record) in records.enumerated() {
                let text = record.segment.text
                    .replacingOccurrences(of: "\t", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                lines.append([
                    "\(index + 1)",
                    format(record.segment.start, digits: 3),
                    format(record.segment.end, digits: 3),
                    format(record.confirmedAt, digits: 3),
                    format(latencies[index], digits: 3),
                    record.segment.language ?? "",
                    text,
                ].joined(separator: "\t"))
            }
            do {
                try (lines.joined(separator: "\n") + "\n").write(toFile: outPath, atomically: true, encoding: .utf8)
                print("Wrote \(outPath)")
            } catch {
                print("Couldn’t write \(outPath): \(error.localizedDescription)")
            }
        }
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        sorted[min(sorted.count - 1, Int((Double(sorted.count) * p).rounded(.up)) - 1)]
    }

    private static func format(_ value: Double, digits: Int = 2) -> String {
        String(format: "%.\(digits)f", value)
    }
}
