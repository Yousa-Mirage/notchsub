import Foundation
import GRDB

/// Development tool: `NotchSub --summarize <file.sqlite | file.tsv> [options]`
///
/// Summarizes a stored session, or a TSV written by `--selftest --out`, without the GUI, and prints the result as
/// Markdown. With `--fake` a deterministic fake model answers, so the whole pipeline runs without any LLM.
enum SummaryTool {
    struct Options: Equatable {
        var path: String
        /// Session id, or `latest`.
        var session = "latest"
        var fake = false
        /// Profile name or id (looked up in the database: the input one, else the app's).
        var profile: String?
        /// Language code to write in; defaults to the app's target language.
        var language: String?
        /// Budget of a fake run: `apple`, `local` or `remote`.
        var fakeBudget = "local"
        /// Store the result in the input database.
        var save = false

        static let usage = """
        用法：NotchSub --summarize <数据库.sqlite | 结果.tsv> [选项]
          --session <id|latest>   要摘要的会话，默认 latest（只用于数据库）
          --profile <名称|id>      使用的 LLM 服务；不写就按设置里的选择
          --fake                  用假模型（不发请求），检查流程
          --budget <apple|local|remote>  --fake 时按哪类服务分段，默认 local
          --lang <代码>            摘要语言，默认设置里的目标语言
          --save                  把结果存进数据库
        TSV 需要表头，至少有 start、end、text 列（秒）；可选 channel 列（me / remote）。
        """

        static func parse(_ args: [String]) -> Options? {
            guard let path = args.first, !path.hasPrefix("--") else { return nil }
            var options = Options(path: path)
            var rest = args.dropFirst()
            while let flag = rest.popFirst() {
                switch flag {
                case "--fake": options.fake = true
                case "--save": options.save = true
                default:
                    guard let value = rest.popFirst() else { return nil }
                    switch flag {
                    case "--session": options.session = value
                    case "--profile": options.profile = value
                    case "--lang": options.language = value
                    case "--budget":
                        guard ["apple", "local", "remote"].contains(value) else { return nil }
                        options.fakeBudget = value
                    default: return nil
                    }
                }
            }
            return options
        }
    }

    static func run(_ options: Options) async -> Int32 {
        do {
            let isTSV = options.path.lowercased().hasSuffix(".tsv")
            let database = try isTSV ? nil : AppDatabase.openOnDisk(at: URL(fileURLWithPath: options.path))
            let sessionId: UUID?
            let lines: [TranscriptLine]
            if let database {
                (sessionId, lines) = try loadSession(database, options.session)
            } else {
                sessionId = nil
                lines = try transcriptLines(tsv: try String(contentsOfFile: options.path, encoding: .utf8))
            }
            let transcript = SummaryTranscript(lines: lines)
            let language = options.language ?? UserDefaults.standard.string(forKey: "targetLanguage") ?? "en"

            let profile: LLMProfile
            let provider: any LLMProvider
            if options.fake {
                profile = fakeProfile(options.fakeBudget)
                provider = FakeSummaryProvider()
            } else {
                let store = LLMProfileStore(database: try database ?? AppDatabase.openOnDisk())
                guard let found = try findProfile(options.profile, in: store) else {
                    print("找不到 LLM 服务\(options.profile.map { "“\($0)”" } ?? "")。可用：\(try store.profiles().map(\.name).joined(separator: "、"))")
                    return 1
                }
                profile = found
                provider = try store.provider(for: profile)
            }
            let budget = SummaryPrompt.budget(for: profile)
            let chunks = transcript.chunks(budget: budget)
            print("[summary] \(transcript.lines.count) 句，分 \(chunks.count) 段，服务 \(profile.name)（\(profile.effectiveModel)），语言 \(language)")

            let started = ContinuousClock.now
            let summarizer = MeetingSummarizer(provider: provider, configuration: .init(
                languageName: LLMTranslator.englishName(for: language), budget: budget
            ))
            let output = try await summarizer.summarize(transcript) { progress in
                print("[summary] \(progress.completed)/\(progress.total)")
            }
            let seconds = Double(started.duration(to: .now).milliseconds) / 1000
            let record = MeetingSummaryRecord(
                id: UUID(), sessionId: sessionId ?? UUID(), createdAt: Date(), finishedAt: Date(), status: .done, error: nil,
                profileId: profile.id, profileName: profile.name, model: profile.effectiveModel, language: language,
                promptVersion: SummaryPrompt.version, chunkCount: output.chunkCount, overview: output.overview, content: output.content
            )
            print(TranscriptExporter.summaryMarkdown(record))
            print(String(format: "[summary] 用时 %.1f 秒", seconds))
            if options.save, let database, let sessionId {
                var running = record
                running.status = .running
                try await database.beginSummary(running)
                try await database.finishSummary(
                    id: record.id, sessionId: sessionId, overview: output.overview, content: output.content, chunkCount: output.chunkCount
                )
                print("[summary] 已存入数据库")
            }
            return 0
        } catch {
            print("摘要失败：\(error.localizedDescription)")
            return 1
        }
    }

    private static func loadSession(_ database: AppDatabase, _ choice: String) throws -> (UUID?, [TranscriptLine]) {
        try database.writer.read { db in
            let session: MeetingSession? = choice == "latest"
                ? try MeetingSession.order(Column("startedAt").desc).fetchOne(db)
                : try MeetingSession.fetchOne(db, key: choice.uppercased())
            guard let session else { throw ToolError("找不到会话 \(choice)") }
            return (session.id, try AppDatabase.transcript(db, sessionId: session.id))
        }
    }

    private static func findProfile(_ query: String?, in store: LLMProfileStore) throws -> LLMProfile? {
        let profiles = try store.profiles()
        guard let query else {
            let defaults = UserDefaults.standard
            return MeetingSummaryService.resolveProfile(
                choice: defaults.string(forKey: "summaryProfile") ?? AppSettings.automaticSummaryProfile,
                translationProfileID: defaults.string(forKey: "translationEngine").flatMap(UUID.init(uuidString:)),
                profiles: profiles
            )
        }
        return profiles.first { $0.id.uuidString == query.uppercased() || $0.name.localizedCaseInsensitiveCompare(query) == .orderedSame }
    }

    /// Reads a TSV with a header row: `start`, `end` (seconds) and `text` columns, optionally `channel`.
    static func transcriptLines(tsv: String) throws -> [TranscriptLine] {
        let rows = tsv.split(whereSeparator: \.isNewline).map { $0.components(separatedBy: "\t") }
        guard let header = rows.first,
              let start = header.firstIndex(of: "start"), let end = header.firstIndex(of: "end"), let text = header.firstIndex(of: "text")
        else { throw ToolError("TSV 需要表头 start、end、text") }
        let channel = header.firstIndex(of: "channel")
        let session = UUID()
        return rows.dropFirst().compactMap { row -> TranscriptLine? in
            guard row.count > max(start, end, text), let from = Double(row[start]), let to = Double(row[end]) else { return nil }
            let segment = SegmentRecord(
                id: UUID(), sessionId: session,
                channel: channel.flatMap { row.indices.contains($0) ? SegmentChannel(rawValue: row[$0]) : nil } ?? .remote,
                startMs: Int(from * 1000), endMs: Int(to * 1000), original: row[text],
                language: nil, flags: [], revision: .live, createdAt: Date()
            )
            return TranscriptLine(segment: segment, translation: nil)
        }
    }

    private static func fakeProfile(_ budget: String) -> LLMProfile {
        var profile = LLMPreset.all.first { $0.id == (budget == "apple" ? "apple" : budget == "remote" ? "openai" : "ollama") }!.makeProfile()
        profile.name = "Fake (\(budget))"
        return profile
    }

    /// Exit code handed from the async run back to `main`.
    final class Status: @unchecked Sendable {
        var code: Int32 = 0
    }

    struct ToolError: LocalizedError {
        var message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
