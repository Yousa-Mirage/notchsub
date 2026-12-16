import Foundation
import Observation

/// Ses → yazı → çeviri → arayüz akışını yönetir.
@MainActor
final class AppController {
    let settings: AppSettings
    let store = SubtitleStore()
    let translator = AppleTranslator()
    /// 会议记录数据库；打开失败时为 `nil`（字幕照常工作，只是不保存）。
    let database: AppDatabase?
    private let recorder: MeetingRecorder?

    private let engine = WhisperEngine()
    private let capture = SystemAudioCapture()
    private let buffer = SampleBuffer()
    private lazy var transcriber = StreamingTranscriber(engine: engine, buffer: buffer)
    private var transcriptionTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    /// 当前临时结果（带时间戳），停止收听时把它作为最后一句保存。
    private var partialSegment: TranscriptSegment?

    /// 正在记录的会话 id（会议记录窗口里不能删除它）。
    nonisolated var activeSessionId: UUID? { recorder?.currentSession?.id }

    init(settings: AppSettings) {
        self.settings = settings

        do {
            let database = try AppDatabase.openOnDisk()
            try database.closeUnfinishedSessions()
            self.database = database
            recorder = MeetingRecorder(database: database)
        } catch {
            database = nil
            recorder = nil
            store.errorMessage = "无法打开会议记录数据库：\(error.localizedDescription)"
        }
        recorder?.onError = { [weak store] message in
            Task { @MainActor in store?.errorMessage = message }
        }

        let buffer = buffer
        let recorder = recorder
        capture.onSamples = { samples in
            buffer.append(samples)
            recorder?.appendAudio(samples)
        }
        capture.onLevel = { [weak store] level in
            Task { @MainActor in store?.level = level }
        }
        capture.onDefaultOutputChanged = { [weak self] in
            Task { @MainActor in self?.restartCaptureIfNeeded() }
        }
    }

    func bootstrap() {
        translator.configure(source: settings.source, target: settings.target)
        Task { await translator.loadTargetLanguages() }
        loadModel()
    }

    // MARK: - Model

    func loadModel() {
        let variant = settings.modelVariant
        guard engine.loadedVariant != variant else { return }
        let resume = store.wantsListening
        stopCapture()
        store.wantsListening = resume
        loadTask?.cancel()
        let engine = engine
        let endpoint = ModelHub.endpoint(from: settings.modelEndpoint)
        loadTask = Task { [weak self] in
            await engine.load(variant: variant, endpoint: endpoint) { state in
                Task { @MainActor in
                    guard let self else { return }
                    self.store.engineState = state
                    if state == .ready, self.store.wantsListening { self.startCapture() }
                }
            }
        }
    }

    // MARK: - Dinleme

    func startListening() {
        store.wantsListening = true
        store.errorMessage = nil
        if store.engineState == .ready { startCapture() }
    }

    func stopListening() {
        store.wantsListening = false
        stopCapture()
        recorder?.end()
    }

    func toggleListening() {
        store.wantsListening ? stopListening() : startListening()
    }

    private func startCapture() {
        guard !store.isCapturing else { return }
        buffer.clear()
        // 换模型、换输出设备时会重启采集，但仍属于同一个会话。
        // 在采集开始前创建会话，让会话起点、音频存档开头和转写缓冲区的样本计数严格对齐。
        recorder?.begin(
            originSeconds: Double(buffer.totalCount()) / SystemAudioCapture.targetSampleRate,
            sourceLanguage: settings.source == .auto ? nil : settings.source.code,
            targetLanguage: settings.target.code,
            asrEngine: "whisper",
            asrModel: settings.modelVariant,
            archiveAudio: settings.archiveAudio
        )
        do {
            try capture.start()
        } catch {
            store.errorMessage = error.localizedDescription
            return
        }
        store.isCapturing = true
        startTranscription()
    }

    private func stopCapture() {
        transcriptionTask?.cancel()
        transcriptionTask = nil
        capture.stop()
        buffer.clear()
        store.isCapturing = false
        store.level = 0
        // Ekranda yarım kalan metni kesin satıra taşı.
        if let partial = partialSegment {
            confirm(partial)
        }
        partialSegment = nil
        store.clearPartial()
    }

    private func restartCaptureIfNeeded() {
        guard store.isCapturing else { return }
        transcriptionTask?.cancel()
        capture.stop()
        store.isCapturing = false
        startCapture()
    }

    private func startTranscription() {
        transcriptionTask?.cancel()
        let language = settings.source == .auto ? nil : settings.source.code
        let transcriber = transcriber
        let events = StreamingTranscriber.Events(
            partial: { [weak self] segment in
                Task { @MainActor in self?.updatePartial(segment) }
            },
            confirmed: { [weak self] segment in
                Task { @MainActor in self?.confirm(segment) }
            },
            error: { [weak self] message in
                Task { @MainActor in self?.store.errorMessage = message }
            }
        )
        transcriptionTask = Task.detached(priority: .userInitiated) {
            await transcriber.run(language: language, events: events)
        }
    }

    // MARK: - Altyazı akışı

    private func updatePartial(_ segment: TranscriptSegment?) {
        // 被标记的临时结果不显示（停止收听时仍会作为最后一句保存）。
        let visible = segment?.flags.isEmpty ?? true
        let text = visible ? segment?.text ?? "" : ""
        let language = segment?.language
        guard store.isCapturing || text.isEmpty else { return }
        partialSegment = segment
        store.partialOriginal = text
        guard !text.isEmpty else {
            store.partialTranslation = nil
            return
        }
        let needs = translator.needsTranslation(detectedLanguage: language)
        store.partialNeedsTranslation = needs
        guard needs else { return }
        translator.translatePartial(text) { [weak store] translation in
            guard let store, !store.partialOriginal.isEmpty, let translation else { return }
            store.partialTranslation = translation
        }
    }

    private func confirm(_ segment: TranscriptSegment) {
        guard segment.flags.isEmpty else {
            // 疑似幻觉等：只保存，不显示也不翻译。
            recorder?.record(segment)
            if partialSegment?.text == segment.text {
                partialSegment = nil
                store.clearPartial()
            }
            return
        }
        let text = segment.text
        let needs = translator.needsTranslation(detectedLanguage: segment.language)
        var line = SubtitleLine(original: text, translation: nil, needsTranslation: needs)
        // Geçici çeviri aynı metne aitse, kesin çeviri gelene kadar onu göster.
        if needs, store.partialOriginal == text { line.translation = store.partialTranslation }
        store.appendConfirmed(line)
        if store.partialOriginal == text {
            store.clearPartial()
            partialSegment = nil
        }
        let id = line.id
        let segmentId = recorder?.record(segment, id: id)
        guard needs else { return }
        let recorder = recorder
        let requested = ContinuousClock.now
        translator.translate(text) { [weak store] result in
            guard let result else { return }
            store?.setTranslation(result.text, for: id)
            if let segmentId {
                let elapsed = requested.duration(to: .now)
                recorder?.recordTranslation(
                    segmentId: segmentId, engine: "apple", targetLanguage: result.targetLanguage, text: result.text,
                    latencyMs: Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
                )
            }
        }
    }

    // MARK: - Ayar değişiklikleri

    func languagesChanged() {
        translator.cancelPartial()
        translator.configure(source: settings.source, target: settings.target)
        if store.isCapturing { startTranscription() }
    }
}
