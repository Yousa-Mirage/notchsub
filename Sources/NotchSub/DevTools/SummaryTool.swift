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
        Usage: NotchSub --summarize <database.sqlite | results.tsv> [options]
          --session <id|latest>   session to summarize, default latest (databases only)
          --profile <name|id>     LLM service to use; defaults to the one chosen in Settings
          --fake                  use a fake model (sends no requests) to check the pipeline
          --budget <apple|local|remote>  how --fake splits the transcript, default local
          --lang <code>           language of the summary, default the target language in Settings
          --save                  store the result in the database
        A TSV needs a header row with at least start, end (seconds) and text columns; channel (me / remote) is optional.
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
            let language = options.language ?? AppSettings.snapshot().targetLanguage ?? "en"

            let profile: LLMProfile
            let provider: any LLMProvider
            if options.fake {
                profile = fakeProfile(options.fakeBudget)
                provider = FakeSummaryProvider()
            } else {
                let store = LLMProfileStore(database: try database ?? AppDatabase.openOnDisk())
                guard let found = try findProfile(options.profile, in: store) else {
                    print("No LLM service\(options.profile.map { " “\($0)”" } ?? "") found. Available: \(try store.profiles().map(\.name).joined(separator: ", "))")
                    return 1
                }
                profile = found
                provider = try store.provider(for: profile)
            }
            let budget = SummaryPrompt.budget(for: profile)
            let chunks = transcript.chunks(budget: budget)
            print("[summary] \(transcript.lines.count) sentences in \(chunks.count) parts, service \(profile.name) (\(profile.effectiveModel)), language \(language)")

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
            print(String(format: "[summary] took %.1f s", seconds))
            if options.save, let database, let sessionId {
                var running = record
                running.status = .running
                try await database.beginSummary(running)
                try await database.finishSummary(
                    id: record.id, sessionId: sessionId, overview: output.overview, content: output.content, chunkCount: output.chunkCount
                )
                print("[summary] saved in the database")
            }
            return 0
        } catch {
            print("Summary failed: \(error.localizedDescription)")
            return 1
        }
    }

    private static func loadSession(_ database: AppDatabase, _ choice: String) throws -> (UUID?, [TranscriptLine]) {
        try database.writer.read { db in
            let session: MeetingSession? = choice == "latest"
                ? try MeetingSession.order(Column("startedAt").desc).fetchOne(db)
                : try MeetingSession.fetchOne(db, key: choice.uppercased())
            guard let session else { throw ToolError("No session \(choice)") }
            return (session.id, try AppDatabase.transcript(db, sessionId: session.id))
        }
    }

    private static func findProfile(_ query: String?, in store: LLMProfileStore) throws -> LLMProfile? {
        let profiles = try store.profiles()
        guard let query else {
            let settings = AppSettings.snapshot()
            return MeetingSummaryService.resolveProfile(
                choice: settings.summaryProfile, translation: settings.translationEngine, profiles: profiles
            )
        }
        return profiles.first { $0.id.uuidString == query.uppercased() || $0.name.localizedCaseInsensitiveCompare(query) == .orderedSame }
    }

    /// Reads a TSV with a header row: `start`, `end` (seconds) and `text` columns, optionally `channel`.
    static func transcriptLines(tsv: String) throws -> [TranscriptLine] {
        let rows = tsv.split(whereSeparator: \.isNewline).map { $0.components(separatedBy: "\t") }
        guard let header = rows.first,
              let start = header.firstIndex(of: "start"), let end = header.firstIndex(of: "end"), let text = header.firstIndex(of: "text")
        else { throw ToolError("The TSV needs a header row with start, end and text") }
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
