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
            if let summary = model.selectedSummary {
                TranscriptDetailView(model: model, summary: summary)
                    .id(summary.id)
            } else if model.hits != nil {
                ContentUnavailableView.search(text: model.query)
            } else {
                ContentUnavailableView(
                    L("No Meetings Yet"),
                    systemImage: "text.bubble",
                    description: Text(L("Meetings you listen to are saved here."))
                )
            }
        }
        .frame(minWidth: 720, minHeight: 440)
        .alert(
            L("Something went wrong"),
            isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } }),
            actions: { Button(L("OK")) { model.errorMessage = nil } },
            message: { Text(model.errorMessage ?? "") }
        )
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L("Search original and translation"), text: $model.query)
                    .textFieldStyle(.plain)
                if !model.query.isEmpty {
                    Button { model.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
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
                    Label(L("Back Up Database…"), systemImage: "externaldrive")
                }
                .buttonStyle(.borderless)
                Spacer()
            }
            .padding(10)
        }
    }
}

private struct SessionRow: View {
    let summary: SessionSummary
    let isActive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(TranscriptExporter.title(of: summary.session))
                    .font(.headline)
                    .lineLimit(1)
                if isActive {
                    Image(systemName: "record.circle").foregroundStyle(.red).help(L("Recording"))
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
        if let ended = summary.session.endedAt {
            parts.append(TranscriptExporter.clock(Int(ended.timeIntervalSince(summary.session.startedAt) * 1000), withHours: false))
        }
        parts.append(L("%d sentences", summary.segmentCount))
        return parts.joined(separator: " · ")
    }
}

private struct TranscriptDetailView: View {
    @Bindable var model: MeetingHistoryModel
    let summary: SessionSummary
    @State private var title = ""
    @State private var confirmDelete = false

    private var session: MeetingSession { summary.session }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            transcript
        }
        .onAppear { title = session.title ?? "" }
        .confirmationDialog(L("Delete this meeting?"), isPresented: $confirmDelete) {
            Button(L("Delete"), role: .destructive) { model.delete(session) }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("The transcript, translations and audio of this meeting will be permanently deleted."))
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(TranscriptExporter.title(of: session), text: $title)
                .textFieldStyle(.plain)
                .font(.title2.weight(.semibold))
                .onSubmit { model.rename(session, to: title) }
            Text(metadata).font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if model.audioURL(for: session) != nil {
                    if model.playingSessionId == session.id {
                        Button { model.stopPlayback() } label: { Label(L("Stop"), systemImage: "stop.fill") }
                    } else {
                        Button { model.play(session) } label: { Label(L("Play"), systemImage: "play.fill") }
                    }
                    Button { model.revealAudio(of: session) } label: {
                        Label(L("Show Audio in Finder"), systemImage: "folder")
                    }
                }
                Menu {
                    Button(L("Markdown…")) { model.export(session, as: .markdown) }
                    Button(L("SRT Subtitles…")) { model.export(session, as: .srt) }
                } label: {
                    Label(L("Export"), systemImage: "square.and.arrow.up")
                }
                .fixedSize()
                Spacer()
                Toggle(L("Show flagged sentences"), isOn: $model.showFlagged)
                    .toggleStyle(.checkbox)
                    .help(L("Sentences that look like Whisper hallucinations or have low confidence are hidden from subtitles but still saved."))
                Button(role: .destructive) { confirmDelete = true } label: {
                    Label(L("Delete"), systemImage: "trash")
                }
                .disabled(model.isActive(session))
                .help(model.isActive(session) ? L("Stop listening before deleting this meeting.") : "")
            }
            .controlSize(.small)
        }
        .padding(16)
    }

    private var metadata: String {
        var parts = [session.startedAt.formatted(date: .complete, time: .shortened)]
        if let ended = session.endedAt {
            parts.append(TranscriptExporter.clock(Int(ended.timeIntervalSince(session.startedAt) * 1000), withHours: true))
        }
        let languages = [session.sourceLanguage ?? L("Auto"), session.targetLanguage].compactMap { $0 }
        parts.append(languages.joined(separator: " → "))
        if let model = session.asrModel { parts.append(model) }
        return parts.joined(separator: " · ")
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(model.visibleLines) { line in
                        LineRow(
                            line: line,
                            isHit: model.hits?.segmentIds.contains(line.id) ?? false,
                            canPlay: model.audioURL(for: session) != nil,
                            play: { model.play(session, fromMs: line.segment.startMs) }
                        )
                        .id(line.id)
                    }
                }
                .padding(12)
            }
            .onAppear { scrollToFirstHit(proxy) }
            .onChange(of: model.hits) { scrollToFirstHit(proxy) }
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
    let isHit: Bool
    let canPlay: Bool
    let play: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Button(action: play) {
                Text(TranscriptExporter.clock(line.segment.startMs, withHours: false))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(canPlay ? Color.accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .disabled(!canPlay)
            .help(canPlay ? L("Play from here") : "")
            .frame(width: 52, alignment: .trailing)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if !line.segment.flags.isEmpty {
                        Image(systemName: "flag.fill").font(.caption).foregroundStyle(.orange)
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

/// Meeting records window (created on first open, kept after closing, restored in place on the next open).
@MainActor
final class MeetingHistoryWindowController {
    private var window: NSWindow?
    private let makeModel: () -> MeetingHistoryModel?
    private var model: MeetingHistoryModel?

    init(makeModel: @escaping () -> MeetingHistoryModel?) {
        self.makeModel = makeModel
    }

    func show() {
        if window == nil {
            guard let model = makeModel() else { return }
            model.start()
            self.model = model
            let controller = NSHostingController(rootView: MeetingHistoryView(model: model))
            let window = NSWindow(contentViewController: controller)
            window.title = L("Meeting Records")
            window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 900, height: 600))
            window.center()
            window.setFrameAutosaveName("MeetingHistory")
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
