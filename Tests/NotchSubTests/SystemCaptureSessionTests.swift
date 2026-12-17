import CoreAudio
import Foundation
import Testing
@testable import NotchSub

/// System audio stand-in: fails the next `failures` starts, and `emit` delivers samples like the audio queue does.
final class FakeSystemAudioSource: SystemAudioSource {
    var onSamples: (([Float]) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onDefaultOutputChanged: (() -> Void)?
    var failures = 0
    /// What a failing start throws.
    var failure: Error?
    private(set) var startAttempts = 0
    private(set) var isRunning = false

    struct StartFailed: LocalizedError {
        var errorDescription: String? { "The tap could not be created." }
    }

    func start() throws {
        startAttempts += 1
        if let failure { throw failure }
        if failures > 0 {
            failures -= 1
            throw StartFailed()
        }
        isRunning = true
    }

    func stop() {
        isRunning = false
        levels?.yield(0)
    }

    private var levels: AsyncStream<Float>.Continuation?
    private var quantize: @Sendable (Float) -> Float = { $0 }

    func levelUpdates(maxRate: Double, quantize: @escaping @Sendable (Float) -> Float) -> AsyncStream<Float> {
        let (stream, continuation) = AsyncStream.makeStream(of: Float.self)
        levels = continuation
        self.quantize = quantize
        return stream
    }

    /// Delivers a level like the audio queue does: to the watchdog's callback, and quantized to the meter stream.
    func emitLevel(_ level: Float) {
        onLevel?(level)
        levels?.yield(quantize(level))
    }

    func emit(_ samples: [Float]) {
        precondition(isRunning, "no samples arrive while the tap is stopped")
        onSamples?(samples)
    }
}

/// Records the delegate calls; `willStart` runs at `captureWillStart` (where the app begins the session).
@MainActor
final class CaptureDelegateSpy: SystemCaptureSessionDelegate {
    var captureCanStart = true
    var willStart: () -> Void = {}
    private(set) var events: [String] = []

    func captureWillStart() {
        events.append("willStart")
        willStart()
    }

    func captureDidStart() { events.append("didStart") }
    func captureWillStop() { events.append("willStop") }
    func captureSourceDidStop() { events.append("sourceDidStop") }
    func captureDidStop() { events.append("didStop") }
    func captureGaveUp() { events.append("gaveUp") }

    func clearEvents() { events = [] }
}

/// A capture session on a fake source with short retry delays and a watchdog that never ticks during a test.
@MainActor
struct CaptureFixture {
    let source = FakeSystemAudioSource()
    let store = SubtitleStore()
    let buffer = SampleBuffer()
    let delegate = CaptureDelegateSpy()
    let session: SystemCaptureSession

    init(
        recorder: MeetingRecorder? = nil,
        restartAttempts: Int = 2,
        otherProcessPlaying: Bool = false,
        configure: (inout CaptureTunables) -> Void = { _ in }
    ) {
        var tunables = CaptureTunables()
        tunables.watchdogInterval = 3600
        tunables.restartRetryDelay = 0.01
        tunables.wakeDelay = 0.01
        tunables.restartAttempts = restartAttempts
        configure(&tunables)
        session = SystemCaptureSession(
            source: source, buffer: buffer, recorder: recorder, store: store, tunables: tunables,
            otherProcessPlaying: { otherProcessPlaying }, playingProcessNames: { [] }
        )
        session.delegate = delegate
        store.wantsListening = true
        session.listeningStarted()
    }

    /// Waits (up to two seconds) until `condition` holds; the retries run on short timers.
    func waitUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
@Suite struct SystemCaptureSessionTests {
    @Test func startsAndStopsInTheDocumentedOrder() {
        let fixture = CaptureFixture()
        #expect(fixture.session.start())
        #expect(fixture.store.isCapturing)
        #expect(fixture.delegate.events == ["willStart", "didStart"])

        fixture.session.stop()
        #expect(!fixture.store.isCapturing)
        #expect(!fixture.source.isRunning)
        #expect(fixture.delegate.events == ["willStart", "didStart", "willStop", "sourceDidStop", "didStop"])
    }

    @Test func doesNotStartWithoutAnEngine() {
        let fixture = CaptureFixture()
        fixture.delegate.captureCanStart = false
        #expect(!fixture.session.start())
        #expect(fixture.source.startAttempts == 0)
        #expect(fixture.delegate.events.isEmpty)
    }

    @Test func aFailedStartShowsTheErrorUntilTheCaptureRuns() {
        let fixture = CaptureFixture()
        fixture.source.failures = 1
        #expect(!fixture.session.start())
        #expect(fixture.store.primaryNotice?.source == .capture)
        #expect(fixture.session.start())
        #expect(fixture.store.primaryNotice == nil)
    }

    @Test func restartRetriesUntilTheTapComesBack() async {
        let fixture = CaptureFixture(restartAttempts: 3)
        fixture.session.start()
        fixture.delegate.clearEvents()
        // The immediate restart and the first retry fail; the second retry works.
        fixture.source.failures = 2
        fixture.session.restart()
        #expect(!fixture.store.isCapturing)
        await fixture.waitUntil { fixture.store.isCapturing }
        #expect(fixture.store.isCapturing)
        #expect(fixture.source.startAttempts == 4)
        #expect(!fixture.delegate.events.contains("gaveUp"))
        // A restart doesn't stop the microphone or end the sentence.
        #expect(!fixture.delegate.events.contains("sourceDidStop"))
        #expect(fixture.store.primaryNotice == nil)
    }

    @Test func restartGivesUpAfterTheLastAttempt() async {
        let fixture = CaptureFixture(restartAttempts: 2)
        fixture.session.start()
        fixture.source.failures = 100
        fixture.session.restart()
        await fixture.waitUntil { fixture.delegate.events.contains("gaveUp") }
        #expect(fixture.delegate.events.last == "gaveUp")
        // One immediate attempt, then one per retry delay.
        #expect(fixture.source.startAttempts == 1 + 1 + 2)
        #expect(fixture.store.primaryNotice?.source == .capture)
    }

    @Test func aPendingRetryIsDroppedWhenListeningStops() async throws {
        let fixture = CaptureFixture()
        fixture.session.start()
        fixture.source.failures = 1
        fixture.session.restart()
        fixture.store.wantsListening = false
        fixture.session.cancelRetry()
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.source.startAttempts == 2)
        #expect(!fixture.store.isCapturing)
        #expect(!fixture.delegate.events.contains("gaveUp"))
    }

    @Test func suspendKeepsListeningAndResumeStartsAgain() async {
        let fixture = CaptureFixture()
        fixture.session.start()
        fixture.delegate.clearEvents()

        fixture.session.suspend()
        #expect(!fixture.store.isCapturing)
        #expect(fixture.store.wantsListening)
        #expect(fixture.delegate.events == ["willStop", "sourceDidStop", "didStop"])

        // The first attempt after waking fails (the devices are still settling); the next one works.
        fixture.source.failures = 1
        fixture.session.resume()
        await fixture.waitUntil { fixture.store.isCapturing }
        #expect(fixture.store.isCapturing)
        #expect(fixture.delegate.events.suffix(2) == ["willStart", "didStart"])
    }

    @Test func resumeWithoutListeningDoesNothing() async throws {
        let fixture = CaptureFixture()
        fixture.store.wantsListening = false
        fixture.session.resume()
        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.source.startAttempts == 0)
    }

    @Test func wakeWithoutSleepTearsDownTheOldCaptureFirst() async {
        let fixture = CaptureFixture()
        fixture.session.start()
        fixture.delegate.clearEvents()
        fixture.session.resume()
        #expect(fixture.delegate.events == ["willStop", "sourceDidStop", "didStop"])
        await fixture.waitUntil { fixture.store.isCapturing }
        #expect(fixture.store.isCapturing)
    }

    @Test func theMeterGetsQuantizedLevelsOnlyWhileCapturing() async {
        let fixture = CaptureFixture()
        fixture.session.start()
        fixture.source.emitLevel(0.02)
        await fixture.waitUntil { fixture.store.level > 0 }
        #expect(fixture.store.level == LevelMeterScale.quantize(0.02))
        #expect(LevelMeterScale.litBars(fixture.store.level) == LevelMeterScale.litBars(0.02))

        fixture.session.stop()
        #expect(fixture.store.level == 0)
        // A level still in flight after the stop doesn't light the meter again.
        fixture.source.emitLevel(0.5)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fixture.store.level == 0)
    }

    @Test func digitalSilenceWhileAnotherAppPlaysPostsThePermissionNotice() async {
        let fixture = CaptureFixture(otherProcessPlaying: true) { tunables in
            tunables.watchdogInterval = 0.01
            tunables.permissionTimeout = 0.05
        }
        fixture.session.start()
        for _ in 0 ..< 200 where fixture.store.primaryNotice == nil {
            fixture.source.emitLevel(0)
            try? await Task.sleep(for: .milliseconds(5))
        }
        let notice = fixture.store.primaryNotice
        #expect(notice?.source == .capturePermission)
        #expect(notice?.action == .openSystemAudioSettings)
        #expect(notice?.severity == .warning)

        // Sound arrives: the notice goes.
        for _ in 0 ..< 200 where fixture.store.primaryNotice != nil {
            fixture.source.emitLevel(0.05)
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fixture.store.primaryNotice == nil)
    }

    @Test func aRefusedTapExplainsThePermission() {
        let fixture = CaptureFixture()
        fixture.source.failure = AudioCaptureError.coreAudio("Could not create the system audio tap", kAudioDevicePermissionsError)
        #expect(!fixture.session.start())
        #expect(fixture.store.primaryNotice?.source == .capture)
        #expect(fixture.store.primaryNotice?.action == .openSystemAudioSettings)
        #expect(fixture.store.primaryNotice?.message == SystemAudioPermission.deniedMessage)
    }
}
