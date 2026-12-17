import Foundation

/// Exports a meeting record as Markdown or SRT subtitles. Flagged sentences (suspected hallucinations, echo, etc.) are not exported by default.
/// When the meeting has microphone ("me") sentences, every sentence is labelled with its speaker.
enum TranscriptExporter {
    static func markdown(
        session: MeetingSession,
        lines: [TranscriptLine],
        summary: MeetingSummaryRecord? = nil,
        includeFlagged: Bool = false,
        timeZone: TimeZone = .current
    ) -> String {
        var output = "# \(title(of: session, timeZone: timeZone))\n\n"
        var meta: [String] = ["- \(dateText(session.startedAt, timeZone: timeZone))"]
        if let duration = session.durationMs {
            meta.append("- \(TimeFormat.clock(duration, withHours: true))")
        }
        let languages = [session.sourceLanguage, session.targetLanguage].compactMap { $0 }
        if !languages.isEmpty { meta.append("- \(languages.joined(separator: " → "))") }
        meta.append("- \([session.asrEngine, session.asrModel].compactMap { $0 }.joined(separator: " / "))")
        output += meta.joined(separator: "\n") + "\n\n"
        if let summary {
            // The transcript gets its own heading after the summary.
            output += summaryMarkdown(summary) + "## \(String(localized: "Transcript"))\n\n"
        }
        let lines = exported(lines, includeFlagged: includeFlagged)
        let labelled = hasSpeakers(lines)
        for line in lines {
            let speaker = labelled ? " \(line.segment.channel.speakerLabel):" : ""
            output += "**[\(TimeFormat.clock(line.segment.startMs, withHours: false))]\(speaker)** \(line.segment.original)\n"
            if let translation = line.translation?.text, !translation.isEmpty {
                output += "> \(translation)\n"
            }
            output += "\n"
        }
        return output
    }

    static func srt(lines: [TranscriptLine], includeTranslation: Bool = true, includeFlagged: Bool = false) -> String {
        var output = ""
        let lines = exported(lines, includeFlagged: includeFlagged)
        let labelled = hasSpeakers(lines)
        for (index, line) in lines.enumerated() {
            let end = max(line.segment.endMs, line.segment.startMs + 1)
            output += "\(index + 1)\n"
            output += "\(TimeFormat.srt(line.segment.startMs)) --> \(TimeFormat.srt(end))\n"
            output += (labelled ? "\(line.segment.channel.speakerLabel): " : "") + line.segment.original + "\n"
            if includeTranslation, let translation = line.translation?.text, !translation.isEmpty {
                output += translation + "\n"
            }
            output += "\n"
        }
        return output
    }

    static func title(of session: MeetingSession, timeZone: TimeZone = .current) -> String {
        if let title = session.title, !title.isEmpty { return title }
        return dateText(session.startedAt, timeZone: timeZone)
    }

    /// A default name suitable for a file name, for example `2026-12-17 14-05`.
    static func fileName(for session: MeetingSession, timeZone: TimeZone = .current) -> String {
        if let title = session.title, !title.isEmpty {
            return title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        }
        return TimeFormat.posix(session.startedAt, format: "yyyy-MM-dd HH-mm", timeZone: timeZone)
    }

    /// Whether the lines include the user's own ("me") sentences, so speakers need telling apart.
    static func hasSpeakers(_ lines: [TranscriptLine]) -> Bool {
        lines.contains { $0.segment.channel == .me }
    }

    private static func exported(_ lines: [TranscriptLine], includeFlagged: Bool) -> [TranscriptLine] {
        includeFlagged ? lines : lines.filter { $0.segment.flags.isEmpty }
    }

    private static func dateText(_ date: Date, timeZone: TimeZone) -> String {
        TimeFormat.posix(date, format: "yyyy-MM-dd HH:mm", timeZone: timeZone)
    }
}
