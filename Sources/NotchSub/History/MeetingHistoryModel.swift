import AVFoundation
import AppKit
import GRDB
import Observation
import UniformTypeIdentifiers

/// 会议记录窗口的状态：会话列表（随检索词过滤）、选中会话的逐句记录、音频回放。
/// 列表和逐句记录都用 `ValueObservation` 跟踪数据库，收听中的会议会实时更新。
@MainActor
@Observable
final class MeetingHistoryModel {
    private struct Snapshot: Sendable {
        var sessions: [SessionSummary]
        var hits: SearchHits?
    }

    let database: AppDatabase
    let audioDirectory: URL
    /// 正在记录的会话（不能删除）。
    let activeSessionId: () -> UUID?

    var query = "" { didSet { if query != oldValue { observeSessions(debounce: true) } } }
    var selection: UUID? { didSet { if selection != oldValue { observeTranscript() } } }
    var showFlagged = false
    var errorMessage: String?

    private(set) var sessions: [SessionSummary] = []
    private(set) var hits: SearchHits?
    private(set) var lines: [TranscriptLine] = []
    private(set) var playingSessionId: UUID?

    @ObservationIgnored private var sessionsTask: Task<Void, Never>?
    @ObservationIgnored private var transcriptTask: Task<Void, Never>?
    @ObservationIgnored private var playbackEngine: AVAudioEngine?
    @ObservationIgnored private var playbackToken = 0

    init(database: AppDatabase, audioDirectory: URL = AppPaths.sessions, activeSessionId: @escaping () -> UUID?) {
        self.database = database
        self.audioDirectory = audioDirectory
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

    func stop() {
        sessionsTask?.cancel()
        transcriptTask?.cancel()
        stopPlayback()
    }

    // MARK: - 观察数据库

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

    // MARK: - 操作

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
        guard let name = session.audioPath else { return nil }
        let url = audioDirectory.appendingPathComponent(name)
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
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .plainText]
        panel.nameFieldStringValue = "\(TranscriptExporter.fileName(for: session)).\(format.fileExtension)"
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = switch format {
        case .markdown: TranscriptExporter.markdown(session: session, lines: lines, includeFlagged: showFlagged)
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

    // MARK: - 回放

    /// 从某一时刻开始播放会话音频。
    ///
    /// 不用 `AVAudioPlayer`：ADTS 没有索引，它按码率估算时长和跳转位置，长录音里会跳偏。
    /// `AVAudioFile` 会扫描全部帧，按帧号定位是精确的。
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
        // 先换令牌，停止时触发的完成回调就不会误停下一次播放。
        playbackToken &+= 1
        playbackEngine?.stop()
        playbackEngine = nil
        playingSessionId = nil
    }
}
