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
        用法：NotchSub --selftest <音频文件> [选项]
          --engine <引擎>     whisper 或 speech（Apple SpeechTranscriber），默认 whisper
          --model <变体>      Whisper 模型变体，默认 \(ModelOption.default.variant)
          --lang <代码|auto>  源语言，默认 en；auto 为自动识别
          --speed <倍数>      送入速度，默认 1（实时）
          --out <文件.tsv>    把每句结果写成 TSV
          --db <文件.sqlite>  把会话和每句结果写进这个数据库
        兼容旧写法：NotchSub --selftest <音频文件> <模型变体>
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
        let endpoint = ModelHub.endpoint(from: UserDefaults.standard.string(forKey: AppSettings.modelEndpointKey) ?? "")
        let transcriber: any TranscriptionEngine
        do {
            transcriber = try await factory.makeEngine(for: plan, buffer: buffer, endpoint: endpoint) { state in print("[engine]", state) }
        } catch {
            print("引擎准备失败：\(error.localizedDescription)")
            return
        }
        let loadSeconds = loadStart.duration(to: clock.now).seconds
        print(String(format: "[load] %.1f 秒", loadSeconds))
        let modelName = transcriber.modelID ?? "?"

        guard let samples = try? AudioProcessor.loadAudioAsFloatArray(fromPath: options.path) else {
            print("无法读取音频文件：\(options.path)")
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
                print("无法打开数据库 \(databasePath)：\(error.localizedDescription)")
                return
            }
            recorder?.onError = { print("数据库错误：", $0) }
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
            error: { print("错误：", $0) }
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

        print("\n—— 结果 ——")
        print("引擎：\(transcriber.engineID)，模型：\(modelName)，加载 \(format(loadSeconds)) 秒")
        print("音频：\(format(audioSeconds)) 秒，送入速度 \(format(speed))×，语言 \(language ?? "auto")，确认 \(records.count) 句")
        if !latencies.isEmpty {
            let sorted = latencies.sorted()
            let mean = sorted.reduce(0, +) / Double(sorted.count)
            print("确认延迟（句尾音频到达 → 确认）：平均 \(format(mean)) 秒，中位数 \(format(percentile(sorted, 0.5)))，P90 \(format(percentile(sorted, 0.9)))，最大 \(format(sorted.last!))")
        }
        if stats.calls > 0 {
            print("推理：\(stats.calls) 次，每次平均 \(format(stats.computeSeconds / Double(stats.calls))) 秒，共处理窗口音频 \(format(stats.audioSeconds)) 秒")
            print("引擎占用：\(format(stats.computeSeconds / runSeconds * 100, digits: 0))%（推理耗时 / 运行时长）")
            print("实时率：\(format(stats.computeSeconds / audioSeconds))（推理耗时 / 音频时长，越小越好）")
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
                print("已写入 \(outPath)")
            } catch {
                print("写入 \(outPath) 失败：\(error.localizedDescription)")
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
