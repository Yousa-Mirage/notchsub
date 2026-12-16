import SwiftUI

/// The summary of the selected meeting, above its transcript: overview, key points, decisions and action items, or
/// the state of a run in progress or failed. Clicking an item jumps to its sentence and plays from there.
struct MeetingSummaryPanel: View {
    @Bindable var model: MeetingHistoryModel
    @Bindable var service: MeetingSummaryService
    let session: MeetingSession
    @AppStorage("summaryPanelExpanded") private var expanded = true

    private var state: MeetingSummaryState { model.summary }
    private var isBusy: Bool { service.isBusy(session.id) }
    private var hasSentences: Bool { model.lines.contains { $0.segment.flags.isEmpty } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                } label: {
                    Label("Summary", systemImage: expanded ? "chevron.down" : "chevron.right")
                        .font(.headline)
                }
                .buttonStyle(.plain)
                if let done = state.done, !isBusy {
                    Text(verbatim: "\(done.profileName) · \(done.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                }
                Spacer()
                actions
            }
            .controlSize(.small)
            if expanded {
                details
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .errorAlert($service.errorMessage)
    }

    @ViewBuilder private var actions: some View {
        if isBusy {
            ProgressView().controlSize(.small)
            Text(progressText).font(.callout).foregroundStyle(.secondary)
            Button("Cancel") { service.cancel(session.id) }
        } else {
            Button(state.done == nil ? String(localized: "Generate Summary") : String(localized: "Regenerate")) {
                expanded = true
                service.summarize(session.id)
            }
            .disabled(disabledReason != nil)
            .help(disabledReason ?? "")
        }
    }

    /// Why the summary can't be generated right now, or `nil`.
    private var disabledReason: String? {
        if case let .unavailable(reason) = service.availability { return reason }
        if model.isActive(session) { return String(localized: "Stop listening before summarizing this meeting.") }
        if !hasSentences { return MeetingSummarizer.SummaryError.emptyTranscript.localizedDescription }
        return nil
    }

    private var progressText: String {
        if service.waitingSessions.contains(session.id) { return String(localized: "Waiting for translations to finish…") }
        if let progress = service.progress[session.id], progress.total > 1 {
            return String(localized: "Summarizing (\(min(progress.completed + 1, progress.total)) of \(progress.total))…")
        }
        return String(localized: "Summarizing…")
    }

    @ViewBuilder private var details: some View {
        if let latest = state.latest, latest.status == .failed, !isBusy {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(String(localized: "Summary failed: \(latest.error ?? "")"))
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer(minLength: 4)
                Button("Retry") { service.summarize(session.id) }
                    .controlSize(.small)
                    .disabled(disabledReason != nil)
            }
        }
        if let done = state.done {
            ScrollView {
                SummaryContentView(record: done) { model.jump(to: $0, in: session) }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)
            .fixedSize(horizontal: false, vertical: true)
        } else if !isBusy, state.latest == nil {
            emptyState
        }
    }

    @ViewBuilder private var emptyState: some View {
        switch service.availability {
        case let .unavailable(reason):
            Text(reason).font(.callout).foregroundStyle(.secondary)
        case let .available(profile):
            VStack(alignment: .leading, spacing: 4) {
                Text("Generate an overview, key points, decisions and action items with \(profile.name).")
                    .font(.callout).foregroundStyle(.secondary)
                SummaryPrivacyNote(profile: profile)
            }
        }
    }
}

/// Overview and lists of a finished summary.
private struct SummaryContentView: View {
    let record: MeetingSummaryRecord
    let jump: (MeetingSummaryItem) -> Void

    var body: some View {
        let content = record.content ?? MeetingSummaryContent()
        VStack(alignment: .leading, spacing: 10) {
            if let overview = record.overview, !overview.isEmpty {
                Text(overview).textSelection(.enabled)
            }
            section(String(localized: "Key Points"), content.keyPoints, symbol: "circle.fill")
            section(String(localized: "Decisions"), content.decisions, symbol: "checkmark.seal")
            section(String(localized: "Action Items"), content.actionItems, symbol: "square")
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func section(_ title: String, _ items: [MeetingSummaryItem], symbol: String) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    SummaryItemRow(item: item, symbol: symbol) { jump(item) }
                }
            }
        }
    }
}

private struct SummaryItemRow: View {
    let item: MeetingSummaryItem
    let symbol: String
    let jump: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: symbol == "circle.fill" ? 5 : 11))
                .foregroundStyle(.secondary)
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.text).textSelection(.enabled)
                let details = [item.owner, item.due].compactMap { $0 }
                if !details.isEmpty {
                    Text(verbatim: details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if let startMs = item.startMs {
                Button(action: jump) {
                    Text(verbatim: (item.approximate ? "~" : "") + TranscriptExporter.clock(startMs, withHours: false))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(item.approximate
                    ? String(localized: "Show the part of the meeting this came from and play from there")
                    : String(localized: "Show the sentence this came from and play from there"))
            }
        }
    }
}

/// Where summarizing sends the transcript: secondary for local services, orange for network ones.
struct SummaryPrivacyNote: View {
    let profile: LLMProfile

    var body: some View {
        Text(profile.isLocal
            ? String(localized: "The full transcript is sent to the model on this Mac or your local network (\(profile.hostDescription)).")
            : String(localized: "The full transcript of the meeting is sent to \(profile.hostDescription)."))
            .font(.callout)
            .foregroundStyle(profile.isLocal ? Color.secondary : Color.orange)
    }
}
