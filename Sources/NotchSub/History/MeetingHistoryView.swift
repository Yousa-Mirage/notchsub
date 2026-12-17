import AppKit
import SwiftUI

/// Meeting records window: the meeting list (searchable) on the left, per-sentence source/translation on the right.
struct MeetingHistoryView: View {
    @Bindable var model: MeetingHistoryModel

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 400)
        } detail: {
            if let summary = model.selectedItem {
                TranscriptDetailView(model: model, summary: summary)
                    .id(summary.id)
            } else if model.hits != nil {
                ContentUnavailableView.search(text: model.query)
            } else {
                ContentUnavailableView(
                    String(localized: "No Meetings Yet"),
                    systemImage: "text.bubble",
                    description: Text("Meetings you listen to are saved here.")
                )
            }
        }
        .frame(minWidth: 720, minHeight: 440)
        .errorAlert($model.errorMessage)
        // Stop observing the database while the window is closed or hidden.
        .background(WindowVisibilityReader { [model] visible in model.setVisible(visible) })
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search original and translation", text: $model.query)
                    .textFieldStyle(.plain)
                if !model.query.isEmpty {
                    Button { model.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear Search")
                    .accessibilityLabel(Text("Clear Search"))
                }
            }
            .padding(7)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
            .padding(10)

            List(model.sessions, selection: $model.selection) { summary in
                SessionRow(summary: summary, isActive: model.isActive(summary.session))
                    .tag(summary.id)
            }
            .listStyle(.sidebar)

            Divider()
            HStack {
                Button { model.backupDatabase() } label: {
                    Label("Back Up All Meeting Records…", systemImage: "externaldrive")
                }
                .buttonStyle(.borderless)
                Spacer()
            }
            .padding(10)
        }
    }
}

private struct SessionRow: View {
    let summary: SessionListItem
    let isActive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(TranscriptExporter.title(of: summary.session))
                    .font(.headline)
                    .lineLimit(1)
                if isActive {
                    Image(systemName: "record.circle").foregroundStyle(.red).help("Recording")
                        .accessibilityLabel(Text("Recording"))
                }
            }
            if let line = summary.firstLine {
                Text(line).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }
            Text(detail).font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
    }

    private var detail: String {
        var parts = [summary.session.startedAt.formatted(date: .abbreviated, time: .shortened)]
        if let duration = summary.session.durationMs {
            parts.append(TimeFormat.clock(duration, withHours: false))
        }
        parts.append(String(localized: "\(summary.segmentCount) sentences"))
        return parts.joined(separator: " · ")
    }
}

private struct TranscriptDetailView: View {
    @Bindable var model: MeetingHistoryModel
    let summary: SessionListItem
    @State private var title = ""
    @State private var confirmDelete = false

    private var session: MeetingSession { summary.session }

    var body: some View {
        // Looked up once per update rather than per row: it asks the file system whether the audio exists.
        let audioURL = model.audioURL(for: session)
        VStack(spacing: 0) {
            header(hasAudio: audioURL != nil)
            Divider()
            if let service = model.summaries {
                MeetingSummaryPanel(model: model, service: service, session: session)
                Divider()
            }
            transcript(canPlay: audioURL != nil)
        }
        .onAppear { title = session.title ?? "" }
        .confirmationDialog("Delete this meeting?", isPresented: $confirmDelete) {
            Button("Delete", role: .destructive) { model.delete(session) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The transcript, translations and audio of this meeting will be permanently deleted.")
        }
    }

    private func header(hasAudio: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(TranscriptExporter.title(of: session), text: $title)
                .textFieldStyle(.plain)
                .font(.title2.weight(.semibold))
                .onSubmit { model.rename(session, to: title) }
            Text(metadata).font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if hasAudio {
                    if model.playingSessionId == session.id {
                        Button { model.stopPlayback() } label: { Label("Stop", systemImage: "stop.fill") }
                    } else {
                        Button { model.play(session) } label: { Label("Play", systemImage: "play.fill") }
                    }
                    Button { model.revealAudio(of: session) } label: {
                        Label("Show Audio in Finder", systemImage: "folder")
                    }
                }
                Menu {
                    Button("Markdown…") { model.export(session, as: .markdown) }
                    Button("SRT Subtitles…") { model.export(session, as: .srt) }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .fixedSize()
                Spacer()
                Toggle("Show flagged sentences", isOn: $model.showFlagged)
                    .toggleStyle(.checkbox)
                    .help("Sentences that were probably misheard (for example made up during silence), are uncertain, or are the other side echoing in your microphone are hidden from subtitles but still saved.")
                Button(role: .destructive) { confirmDelete = true } label: {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(model.isActive(session))
                .help(model.isActive(session) ? String(localized: "Stop listening before deleting this meeting.") : "")
            }
            .controlSize(.small)
        }
        .padding(16)
    }

    private var metadata: String {
        var parts = [session.startedAt.formatted(date: .complete, time: .shortened)]
        if let duration = session.durationMs {
            parts.append(TimeFormat.clock(duration, withHours: true))
        }
        parts.append(MeetingDisplayNames.languages(source: session.sourceLanguage, target: session.targetLanguage))
        var metadata = parts.joined(separator: " · ")
        // Speech recognition and translation on a line of their own: their names are long.
        var engines = [MeetingDisplayNames.speechRecognition(engine: session.asrEngine, model: session.asrModel)]
        engines += MeetingDisplayNames.translations(of: model.lines, profiles: model.profiles())
        metadata += "\n" + engines.joined(separator: " · ")
        return metadata
    }

    private func transcript(canPlay: Bool) -> some View {
        // Label speakers only in meetings where the microphone was transcribed.
        let showSpeakers = model.lines.hasSpeakers(includeFlagged: true)
        let hits = model.hits?.segmentIds ?? []
        let focused = model.focus?.segmentId
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(model.visibleLines) { line in
                        LineRow(
                            line: line,
                            showSpeaker: showSpeakers,
                            isHit: hits.contains(line.id) || focused == line.id,
                            canPlay: canPlay,
                            play: { model.play(session, fromMs: line.segment.startMs) }
                        )
                        .id(line.id)
                    }
                }
                .padding(12)
            }
            .onAppear { scrollToFirstHit(proxy) }
            .onChange(of: model.hits) { scrollToFirstHit(proxy) }
            .onChange(of: model.focus) { _, focus in
                guard let focus else { return }
                withAnimation { proxy.scrollTo(focus.segmentId, anchor: .center) }
            }
        }
    }

    private func scrollToFirstHit(_ proxy: ScrollViewProxy) {
        guard let hits = model.hits,
              let first = model.visibleLines.first(where: { hits.segmentIds.contains($0.id) })
        else { return }
        proxy.scrollTo(first.id, anchor: .center)
    }
}

private struct LineRow: View {
    let line: TranscriptLine
    let showSpeaker: Bool
    let isHit: Bool
    let canPlay: Bool
    let play: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button(action: play) {
                Text(TimeFormat.clock(line.segment.startMs, withHours: false))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(canPlay ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .disabled(!canPlay)
            .help(canPlay ? String(localized: "Play from here") : "")
            .accessibilityLabel(Text(TimeFormat.clock(line.segment.startMs, withHours: false)))
            .accessibilityHint(canPlay ? Text("Play from here") : Text(verbatim: ""))
            .frame(width: 52, alignment: .trailing)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if showSpeaker {
                        SpeakerTag(channel: line.segment.channel)
                    }
                    if !line.segment.flags.isEmpty {
                        Image(systemName: "flag.fill").font(.caption).foregroundStyle(.orange)
                            .help("Hidden from subtitles: probably misheard, uncertain or an echo")
                            .accessibilityLabel(Text("Hidden from subtitles: probably misheard, uncertain or an echo"))
                    }
                    Text(line.segment.original)
                        .foregroundStyle(line.segment.flags.isEmpty ? .primary : .secondary)
                }
                if let translation = line.translation?.text, !translation.isEmpty {
                    Text(translation).foregroundStyle(.secondary)
                }
            }
            .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 6)
        .background(isHit ? Color.yellow.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }
}

/// "Me" / "Others" marker in meetings that have both channels.
private struct SpeakerTag: View {
    let channel: SegmentChannel

    var body: some View {
        let tint: Color = channel == .me ? .accentColor : .secondary
        Text(verbatim: channel.speakerLabel)
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14), in: Capsule())
    }
}
