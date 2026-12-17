import AVFoundation
import Foundation
import GRDB
import Testing
@testable import NotchSub

/// A transcription engine driven by the test: `partial` and `confirm` report segments through the current run's
/// events, as a real engine does from its task.
final class FakeTranscriptionEngine: TranscriptionEngine, @unchecked Sendable {
    let engineID = "fake"
    private let lock = NSLock()
    private var events: TranscriptionEvents?
    private var runs = 0

    /// Number of runs started so far.
    var runCount: Int { lock.withLock { runs } }
    var isRunning: Bool { lock.withLock { events != nil } }

    func run(language: String?, events: TranscriptionEvents) async {
        let run = lock.withLock { () -> Int in
            runs += 1
            self.events = events
            return runs
        }
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
        }
        // A newer run may have started meanwhile; leave its events alone.
        lock.withLock { if runs == run { self.events = nil } }
    }

    func partial(_ segment: TranscriptSegment) { lock.withLock { events }?.partial(segment) }
    func confirm(_ segment: TranscriptSegment) { lock.withLock { events }?.confirmed(segment) }
}

/// Engine coordinator stand-in: the engine is ready (or not) at once.
@MainActor
final class FakeEngines: EngineCoordinating {
    weak var delegate: EngineCoordinatorDelegate?
    var transcriber: (any TranscriptionEngine)?
    private(set) var reloads = 0
    private(set) var prepares = 0
    private(set) var unloads = 0
    /// What `prepare()` reports when no engine is loaded: `nil` keeps it loading.
    var unavailable: EngineUnavailable?
    /// The engine `prepare()` makes ready.
    var engineToLoad: FakeTranscriptionEngine?

    init(engine: FakeTranscriptionEngine?) {
        transcriber = engine
        engineToLoad = engine
    }

    func reload() { reloads += 1 }

    func prepare() {
        prepares += 1
        guard transcriber == nil else { return }
        if let unavailable {
            delegate?.engineUnavailable(unavailable)
        }
    }

    /// The engine finished loading.
    func finishLoading() {
        transcriber = engineToLoad
        delegate?.engineDidBecomeReady()
    }

    func unloadIdleEngine() {
        unloads += 1
        transcriber = nil
    }

    func makeMicrophoneEngine(buffer: SampleBuffer) -> any TranscriptionEngine { FakeTranscriptionEngine() }
}

/// A `ListeningController` on a fake tap and a fake engine, with the real capture session, subtitle flow,
/// translation coordinator (fake translators) and an in-memory recorder that archives audio.
@MainActor
struct ListeningFixture {
    let settings: AppSettings
    let store = SubtitleStore()
    let database: AppDatabase
    let recorder: MeetingRecorder
    let audioDirectory: URL
    let source = FakeSystemAudioSource()
    let buffer = SampleBuffer()
    let engine = FakeTranscriptionEngine()
    let engines: FakeEngines
    let controller: ListeningController
    let ended = EndedSessions()

    @MainActor final class EndedSessions {
        var ids: [UUID] = []
    }

    init(idleUnloadDelay: Duration = ListeningController.idleUnloadDelay) throws {
        let name = "notchsub-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        settings = AppSettings(defaults: defaults)
        settings.sourceLanguage = "en"
        settings.targetLanguage = "zh-Hans"
        settings.archiveAudio = true
        database = try AppDatabase.inMemory()
        audioDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("notchsub-listening-\(UUID().uuidString)", isDirectory: true)
        recorder = MeetingRecorder(database: database, audioDirectory: audioDirectory)
        let translation = TranslationCoordinator(
            settings: settings, store: store, apple: FakeAppleTranslator(), catalog: nil, database: database, recorder: recorder
        )
        engines = FakeEngines(engine: engine)
        var tunables = CaptureTunables()
        tunables.watchdogInterval = 3600
        controller = ListeningController(
            settings: settings, store: store, translation: translation, recorder: recorder, buffer: buffer,
            engines: engines, source: source, tunables: tunables, otherProcessPlaying: { false },
            idleUnloadDelay: idleUnloadDelay
        )
        let ended = ended
        controller.onSessionEnded = { ended.ids.append($0) }
    }

    /// `seconds` of a tone through the fake tap.
    func play(_ seconds: Double) {
        let rate = SystemAudioCapture.targetSampleRate
        source.emit((0 ..< Int(seconds * rate)).map { 0.3 * sin(Float($0) * 2 * .pi * 440 / Float(rate)) })
    }

    /// Waits (up to two seconds) until `condition` holds.
    func waitUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 400 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func segments() async throws -> [SegmentRecord] {
        await recorder.flush()
        return try await database.writer.read { try SegmentRecord.order(Column("startMs")).fetchAll($0) }
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: audioDirectory)
    }
}

@MainActor
@Suite struct ListeningControllerTests {
    @Test func pauseKeepsTheMeetingAndEndClosesItOnce() async throws {
        let fixture = try ListeningFixture()
        defer { fixture.cleanUp() }
        #expect(fixture.store.phase == .idle)

        fixture.controller.startListening()
        #expect(fixture.store.phase == .listening)
        #expect(fixture.store.isCapturing)
        let session = try #require(fixture.recorder.currentSession)

        fixture.controller.pauseListening()
        #expect(fixture.store.phase == .paused)
        #expect(!fixture.store.isCapturing)
        #expect(!fixture.source.isRunning)
        #expect(fixture.recorder.currentSession?.id == session.id)
        #expect(fixture.ended.ids.isEmpty)

        fixture.controller.startListening()
        #expect(fixture.store.phase == .listening)
        #expect(fixture.store.isCapturing)
        #expect(fixture.recorder.currentSession?.id == session.id)

        fixture.controller.endMeeting()
        #expect(fixture.store.phase == .idle)
        #expect(!fixture.store.isCapturing)
        #expect(fixture.recorder.currentSession == nil)
        #expect(fixture.ended.ids == [session.id])

        // Nothing is open any more.
        fixture.controller.endMeeting()
        #expect(fixture.ended.ids == [session.id])
    }

    @Test func togglePauseGoesListeningPausedListening() throws {
        let fixture = try ListeningFixture()
        defer { fixture.cleanUp() }
        fixture.controller.togglePause()
        #expect(fixture.store.phase == .listening)
        fixture.controller.togglePause()
        #expect(fixture.store.phase == .paused)
        fixture.controller.togglePause()
        #expect(fixture.store.phase == .listening)
        fixture.controller.endMeeting()
        #expect(fixture.store.phase == .idle)
    }

    @Test func endingWhilePausedClosesTheMeeting() throws {
        let fixture = try ListeningFixture()
        defer { fixture.cleanUp() }
        fixture.controller.startListening()
        let session = try #require(fixture.recorder.currentSession)
        fixture.controller.pauseListening()
        fixture.controller.endMeeting()
        #expect(fixture.store.phase == .idle)
        #expect(fixture.recorder.currentSession == nil)
        #expect(fixture.ended.ids == [session.id])
    }

    @Test func quittingClosesTheMeetingWithoutTheSummaryHook() throws {
        let fixture = try ListeningFixture()
        defer { fixture.cleanUp() }
        fixture.controller.startListening()
        fixture.controller.pauseListening()
        #expect(fixture.controller.hasOpenMeeting)
        fixture.controller.endMeetingForQuit()
        #expect(fixture.store.phase == .idle)
        #expect(fixture.recorder.currentSession == nil)
        #expect(fixture.ended.ids.isEmpty)
        #expect(!fixture.controller.hasOpenMeeting)
    }

    @Test func pauseSavesTheHalfFinishedSentence() async throws {
        let fixture = try ListeningFixture()
        defer { fixture.cleanUp() }
        fixture.controller.startListening()
        await fixture.waitUntil { fixture.engine.isRunning }
        fixture.play(2)
        fixture.engine.partial(TranscriptSegment(text: "Half a sentence", language: "en", start: 0.5, end: 1.5))
        await fixture.waitUntil { !fixture.store.partialOriginal.isEmpty }

        fixture.controller.pauseListening()
        #expect(fixture.store.partialOriginal.isEmpty)
        #expect(fixture.store.lines.map(\.original) == ["Half a sentence"])
        #expect(try await fixture.segments().map(\.original) == ["Half a sentence"])
    }

    @Test func theTimelineAndTheArchiveSkipThePausedTime() async throws {
        let fixture = try ListeningFixture()
        defer { fixture.cleanUp() }
        fixture.controller.startListening()
        let session = try #require(fixture.recorder.currentSession)
        await fixture.waitUntil { fixture.engine.runCount == 1 && fixture.engine.isRunning }
        fixture.play(3)
        fixture.engine.confirm(TranscriptSegment(text: "Before the pause.", language: "en", start: 1, end: 2))
        await fixture.waitUntil { fixture.store.lines.count == 1 }

        // Paused: the tap is stopped, so no audio arrives however long the pause lasts.
        fixture.controller.pauseListening()
        try await Task.sleep(for: .milliseconds(50))

        fixture.controller.startListening()
        await fixture.waitUntil { fixture.engine.runCount == 2 && fixture.engine.isRunning }
        #expect(fixture.engine.runCount == 2)
        fixture.play(2)
        // Engine times are buffer times: the buffer went on from 3 s.
        fixture.engine.confirm(TranscriptSegment(text: "After the pause.", language: "en", start: 3.5, end: 4.5))
        await fixture.waitUntil { fixture.store.lines.count == 2 }
        fixture.controller.endMeeting()

        let segments = try await fixture.segments()
        #expect(segments.map(\.original) == ["Before the pause.", "After the pause."])
        #expect(segments.map(\.startMs) == [1000, 3500])
        #expect(Set(segments.map(\.sessionId)) == [session.id])
        #expect(fixture.ended.ids == [session.id])

        // One archive with the 5 s that were captured and no gap for the pause.
        let stored = try #require(try await fixture.database.writer.read { try MeetingSession.fetchOne($0) })
        #expect(stored.endedAt != nil)
        let file = try AVAudioFile(forReading: try #require(stored.audioURL(in: fixture.audioDirectory)))
        let seconds = Double(file.length) / file.fileFormat.sampleRate
        #expect(seconds >= 5 && seconds < 5.25)
    }

    @Test func pausingBeforeTheEngineIsReadyRecordsNothing() throws {
        let fixture = try ListeningFixture()
        defer { fixture.cleanUp() }
        fixture.engines.transcriber = nil
        fixture.controller.startListening()
        #expect(fixture.store.phase == .listening)
        #expect(!fixture.store.isCapturing)
        fixture.controller.pauseListening()
        #expect(fixture.store.phase == .paused)
        fixture.controller.endMeeting()
        #expect(fixture.store.phase == .idle)
        #expect(fixture.ended.ids.isEmpty)
    }

    @Test func theEngineLoadsAtStartAndListeningBeginsWhenItIsReady() throws {
        let fixture = try ListeningFixture()
        defer { fixture.cleanUp() }
        fixture.engines.transcriber = nil
        fixture.controller.startListening()
        #expect(fixture.engines.prepares == 1)
        #expect(!fixture.store.isCapturing)
        #expect(fixture.recorder.currentSession == nil)

        fixture.engines.finishLoading()
        #expect(fixture.store.isCapturing)
        #expect(fixture.recorder.currentSession != nil)
    }

    @Test func startingWithoutAModelShowsTheSetupNoticeAndStaysIdle() throws {
        let fixture = try ListeningFixture()
        defer { fixture.cleanUp() }
        fixture.engines.transcriber = nil
        fixture.engines.unavailable = .whisperModelMissing(variant: "small")
        fixture.controller.startListening()
        #expect(fixture.store.phase == .idle)
        #expect(!fixture.source.isRunning)
        #expect(fixture.store.primaryNotice?.source == .engine)
        #expect(fixture.store.primaryNotice?.action == .setUpSpeechRecognition)

        // Once the model is there, the next Start clears the notice.
        fixture.engines.unavailable = nil
        fixture.engines.transcriber = fixture.engine
        fixture.controller.startListening()
        #expect(fixture.store.phase == .listening)
        #expect(fixture.store.primaryNotice == nil)
    }

    @Test func resumingWithoutAModelKeepsTheMeetingPaused() throws {
        let fixture = try ListeningFixture()
        defer { fixture.cleanUp() }
        fixture.controller.startListening()
        let session = try #require(fixture.recorder.currentSession)
        fixture.controller.pauseListening()
        // The model went away while paused (e.g. the settings switched to one that isn't downloaded).
        fixture.engines.transcriber = nil
        fixture.engines.unavailable = .whisperModelMissing(variant: "small")
        fixture.controller.startListening()
        #expect(fixture.store.phase == .paused)
        #expect(fixture.recorder.currentSession?.id == session.id)
        #expect(fixture.ended.ids.isEmpty)
    }

    @Test func theEngineIsUnloadedAfterTheIdleDelayUnlessAMeetingStarts() async throws {
        let fixture = try ListeningFixture(idleUnloadDelay: .milliseconds(30))
        defer { fixture.cleanUp() }
        fixture.controller.startListening()
        fixture.controller.endMeeting()
        // A new meeting within the delay keeps the engine.
        fixture.controller.startListening()
        try await Task.sleep(for: .milliseconds(80))
        #expect(fixture.engines.unloads == 0)

        fixture.controller.endMeeting()
        #expect(fixture.engines.unloads == 0)
        await fixture.waitUntil { fixture.engines.unloads == 1 }
        #expect(fixture.engines.unloads == 1)
        // Pausing is not idle: no unload while a meeting is open.
        fixture.engines.transcriber = fixture.engine
        fixture.controller.startListening()
        fixture.controller.pauseListening()
        try await Task.sleep(for: .milliseconds(80))
        #expect(fixture.engines.unloads == 1)
    }
}
