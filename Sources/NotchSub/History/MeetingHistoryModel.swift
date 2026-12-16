import AVFoundation
import AppKit
import GRDB
import Observation
import UniformTypeIdentifiers

/// State of the meeting records window: the session list (filtered by the search term), the selected session's per-sentence records, and audio playback.
/// Both the list and the per-sentence records track the database with `ValueObservation`, so a meeting being listened to updates live.
@MainActor
@Observable
final class MeetingHistoryModel {
    private struct Snapshot: Sendable {
        var sessions: [SessionSummary]
        var hits: SearchHits?
    }

    let database: AppDatabase
    let audioDirectory: URL
    /// The session currently being recorded (cannot be deleted).
    let activeSessionId: () -> UUID?
    /// Post-meeting summaries; `nil` when unavailable (no database for LLM profiles).
    let summaries: MeetingSummaryService?

    var query = "" { didSet { if query != oldValue { observeSessions(debounce: true) } } }
    var selection: UUID? { didSet { if selection != oldValue { observeTranscript(); observeSummary() } } }
    var showFlagged = false
    var errorMessage: String?

    private(set) var sessions: [SessionSummary] = []
    private(set) var hits: SearchHits?
    private(set) var lines: [TranscriptLine] = []
    private(set) var playingSessionId: UUID?
    /// Summary of the selected session.
    private(set) var summary = MeetingSummaryState()
    /// The sentence a summary item jumped to; the transcript scrolls to it and highlights it.
    private(set) var focus: SegmentFocus?

    @ObservationIgnored private var sessionsTask: Task<Void, Never>?
    @ObservationIgnored private var transcriptTask: Task<Void, Never>?
    @ObservationIgnored private var summaryTask: Task<Void, Never>?
    @ObservationIgnored private var playbackEngine: AVAudioEngine?
    @ObservationIgnored private var playbackToken = 0

    init(
        database: AppDatabase,
        audioDirectory: URL = AppPaths.sessions,
        summaries: MeetingSummaryService? = nil,
        activeSessionId: @escaping () -> UUID?
    ) {
        self.database = database
        self.audioDirectory = audioDirectory
        self.summaries = summaries
        self.activeSessionId = activeSessionId
    }

    var selectedSummary: SessionSummary? {
        sessions.first { $0.id == selection }
    }

    var visibleLines: [TranscriptLine] {
        showFlagged ? lines : lines.filter { $0.segment.flags.isEmpty }
    }

    func start() {
        observeSessions(debounce: false)
    }

    // MARK: - Observing the database

    private func observeSessions(debounce: Bool) {
        sessionsTask?.cancel()
        let query = query
        let observation = ValueObservation.tracking { db -> Snapshot in
            let hits = try AppDatabase.search(db, query)
            return Snapshot(sessions: try AppDatabase.sessionSummaries(db, only: hits?.sessionIds), hits: hits)
        }
        let writer = database.writer
        sessionsTask = Task { [weak self] in
            if debounce {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
            }
            do {
                for try await snapshot in observation.values(in: writer) {
                    guard let self else { return }
                    self.sessions = snapshot.sessions
                    self.hits = snapshot.hits
                    if self.selection == nil || !snapshot.sessions.contains(where: { $0.id == self.selection }) {
                        self.selection = snapshot.sessions.first?.id
                    }
                }
            } catch is CancellationError {
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    private func observeTranscript() {
        transcriptTask?.cancel()
        lines = []
        guard let id = selection else { return }
        let observation = ValueObservation.tracking { try AppDatabase.transcript($0, sessionId: id) }
        let writer = database.writer
        transcriptTask = Task { [weak self] in
            do {
                for try await lines in observation.values(in: writer) {
                    self?.lines = lines
                }
            } catch is CancellationError {
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    private func observeSummary() {
        summaryTask?.cancel()
        summary = MeetingSummaryState()
        focus = nil
        guard let id = selection else { return }
        let observation = ValueObservation.tracking { try AppDatabase.summaryState($0, sessionId: id) }
        let writer = database.writer
        summaryTask = Task { [weak self] in
            do {
                for try await state in observation.values(in: writer) {
                    self?.summary = state
                }
            } catch is CancellationError {
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Actions

    /// Jumps from a summary item to the sentence it came from and plays the audio from there.
    func jump(to item: MeetingSummaryItem, in session: MeetingSession) {
        guard let segmentId = item.segmentIds.first else { return }
        focus = SegmentFocus(segmentId: segmentId, serial: (focus?.serial ?? 0) + 1)
        if let startMs = item.startMs ?? lines.first(where: { $0.id == segmentId })?.segment.startMs {
            play(session, fromMs: startMs)
        }
    }

    func isActive(_ session: MeetingSession) -> Bool {
        activeSessionId() == session.id
    }

    func rename(_ session: MeetingSession, to title: String) {
        perform { try self.database.rename(sessionId: session.id, to: title) }
    }

    func delete(_ session: MeetingSession) {
        guard !isActive(session) else { return }
        if playingSessionId == session.id { stopPlayback() }
        perform { try self.database.deleteSession(session, audioDirectory: self.audioDirectory) }
    }

    func audioURL(for session: MeetingSession) -> URL? {
        guard let url = session.audioURL(in: audioDirectory) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func revealAudio(of session: MeetingSession) {
        guard let url = audioURL(for: session) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    enum ExportFormat {
        case markdown, srt

        var fileExtension: String { self == .markdown ? "md" : "srt" }
    }

    func export(_ session: MeetingSession, as format: ExportFormat) {
        let lines = lines
        let summary = format == .markdown
            ? (try? database.writer.read { try AppDatabase.finishedSummary($0, sessionId: session.id) }) : nil
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .plainText]
        panel.nameFieldStringValue = "\(TranscriptExporter.fileName(for: session)).\(format.fileExtension)"
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = switch format {
        case .markdown: TranscriptExporter.markdown(session: session, lines: lines, summary: summary, includeFlagged: showFlagged)
        case .srt: TranscriptExporter.srt(lines: lines, includeFlagged: showFlagged)
        }
        perform { try text.write(to: url, atomically: true, encoding: .utf8) }
    }

    func backupDatabase() {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "sqlite") ?? .data]
        panel.nameFieldStringValue = "NotchSub \(formatter.string(from: Date())).sqlite"
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform { try self.database.backup(to: url) }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Playback

    /// Plays the session audio starting from a given time.
    ///
    /// Does not use `AVAudioPlayer`: ADTS has no index, so it estimates duration and seek positions from the bitrate, which drifts on long recordings.
    /// `AVAudioFile` scans all frames, so seeking by frame number is exact.
    func play(_ session: MeetingSession, fromMs milliseconds: Int = 0) {
        guard let url = audioURL(for: session) else { return }
        stopPlayback()
        do {
            let file = try AVAudioFile(forReading: url)
            let start = AVAudioFramePosition(Double(max(0, milliseconds)) / 1000 * file.processingFormat.sampleRate)
            guard start < file.length else { return }
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
            playbackToken &+= 1
            let token = playbackToken
            node.scheduleSegment(
                file, startingFrame: start, frameCount: AVAudioFrameCount(file.length - start), at: nil,
                completionCallbackType: .dataPlayedBack
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.playbackToken == token else { return }
                    self.stopPlayback()
                }
            }
            try engine.start()
            node.play()
            playbackEngine = engine
            playingSessionId = session.id
        } catch {
            errorMessage = error.localizedDescription
            stopPlayback()
        }
    }

    func stopPlayback() {
        // Swap the token first, so the completion callback fired by stopping does not wrongly stop the next playback.
        playbackToken &+= 1
        playbackEngine?.stop()
        playbackEngine = nil
        playingSessionId = nil
    }
}

/// A request to scroll the transcript to a sentence; `serial` makes jumping to the same sentence again scroll again.
struct SegmentFocus: Equatable {
    var segmentId: UUID
    var serial: Int
}
