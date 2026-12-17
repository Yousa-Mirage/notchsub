import Foundation

extension TranscriptExporter {
    /// The summary section of a Markdown export, placed before the transcript.
    /// Each item ends with the time of the sentence it came from.
    static func summaryMarkdown(_ summary: MeetingSummaryRecord) -> String {
        var output = "## \(String(localized: "Summary"))\n\n"
        if let overview = summary.overview, !overview.isEmpty {
            output += overview + "\n\n"
        }
        let content = summary.content ?? MeetingSummaryContent()
        let sections: [(String, [MeetingSummaryItem], Bool)] = [
            (String(localized: "Key Points"), content.keyPoints, false),
            (String(localized: "Decisions"), content.decisions, false),
            (String(localized: "Action Items"), content.actionItems, true),
        ]
        for (title, items, isTask) in sections where !items.isEmpty {
            output += "### \(title)\n\n"
            for item in items {
                output += (isTask ? "- [ ] " : "- ") + item.text
                let details = [item.owner, item.due].compactMap { $0 }
                if !details.isEmpty { output += " (\(details.joined(separator: ", ")))" }
                if let startMs = item.startMs {
                    output += " [\(item.approximate ? "~" : "")\(TimeFormat.clock(startMs, withHours: false))]"
                }
                output += "\n"
            }
            output += "\n"
        }
        return output
    }
}
