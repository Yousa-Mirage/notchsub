import AppKit
import Foundation
import os

/// The system audio source (`SystemAudioCapture`; a fake in tests).
protocol SystemAudioSource: AnyObject {
    /// 16 kHz mono samples, called on the audio queue.
    var onSamples: (([Float]) -> Void)? { get set }
    /// RMS level (0...1), called on the audio queue.
    var onLevel: ((Float) -> Void)? { get set }
    /// The default output device changed.
    var onDefaultOutputChanged: (() -> Void)? { get set }
    /// The level for display: at most `maxRate` values per second, only when the `quantize`d value changes, and 0
    /// when the capture stops. One subscriber at a time.
    func levelUpdates(maxRate: Double, quantize: @escaping @Sendable (Float) -> Float) -> AsyncStream<Float>
    func start() throws
    func stop()
}

extension SystemAudioCapture: SystemAudioSource {}

/// What the capture asks of the listening pipeline around starting and stopping, in this order:
/// start: `captureCanStart`, `captureWillStart`, (the tap starts), `captureDidStart`;
/// stop: `captureWillStop`, (the tap stops), `captureSourceDidStop`, `captureDidStop`;
/// restart: `captureWillStop`, (the tap stops), then the start sequence.
@MainActor
protocol SystemCaptureSessionDelegate: AnyObject {
    /// Whether the capture may start: a transcription engine is ready.
    var captureCanStart: Bool { get }
    /// The buffer was emptied and the tap is about to start: begin (or continue) the recorded session, so the
    /// session start, the audio archive and the buffer's sample count line up.
    func captureWillStart()
    /// The tap runs: start transcribing it (and the microphone).
    func captureDidStart()
    /// The tap is about to stop, for good or to restart: stop transcribing it.
    func captureWillStop()
    /// The tap stopped for good (not for a restart): stop the microphone.
    func captureSourceDidStop()
    /// The capture stopped for good and the buffer was emptied: keep the half-finished sentence.
    func captureDidStop()
    /// Restarting failed every time: stop listening (the error stays on screen).
    func captureGaveUp()
}

/// The system audio capture of a listening run: starts and stops the tap, rebuilds it when the default output
/// changes or the watchdog finds it silent (see `CaptureWatchdog`), retries a failed start with a growing delay,
/// and stops and restarts it around sleep and login-session switches. All of it stays in the same session.
///
/// Feeds the samples to the transcription `buffer` and to the recorder's audio archive, and keeps `store.isCapturing`,
/// `store.level` and the capture notices current.
@MainActor
final class SystemCaptureSession {
    weak var delegate: SystemCaptureSessionDelegate?
    /// The buffer the system channel is transcribed from; its sample count is the session timeline.
    let buffer: SampleBuffer

    private let source: any SystemAudioSource
    private let store: SubtitleStore
    /// Thresholds of the silence watchdog and the capture restarts.
    private let tunables: CaptureTunables
    /// Monotonic seconds for the watchdog (must not advance while the Mac sleeps).
    private let uptime: () -> TimeInterval
    /// Whether another app runs audio output (Core Audio); asked by the watchdog only when nothing is heard.
    private let otherProcessPlaying: () -> Bool
    /// Names of the apps playing audio, for the log.
    private let playingProcessNames: () -> [String]
    /// Level callbacks of the system capture since the last watchdog tick.
    private let levelMeter = CaptureLevelMeter()
    /// Rebuilds the system capture when it goes silent while another app plays (see `CaptureWatchdog`).
    private var watchdog = CaptureWatchdog(now: 0)
    /// Notices a missing System Audio Recording permission (see `SilentStartDetector`). Kept for the app's lifetime:
    /// once sound was heard, the permission is known to work.
    private var permission: SilentStartDetector
    private var watchdogTask: Task<Void, Never>?
    /// A pending (re)start of the capture after a failed restart; `nil` when none.
    private var captureRetryTask: Task<Void, Never>?
    private let logger = Logger(category: "capture")
    /// Level meter updates per second at most.
    static let meterRate: Double = 20
    /// Sleep/wake and login-session observers.
    private var powerObservers: [NSObjectProtocol] = []

    init(
        source: any SystemAudioSource,
        buffer: SampleBuffer,
        recorder: MeetingRecorder?,
        store: SubtitleStore,
        tunables: CaptureTunables = .standard,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        otherProcessPlaying: @escaping () -> Bool = OutputActivity.isOtherProcessPlaying,
        playingProcessNames: @escaping () -> [String] = OutputActivity.playingProcessNames
    ) {
        self.source = source
        self.buffer = buffer
        self.store = store
        self.tunables = tunables
        self.uptime = uptime
        self.otherProcessPlaying = otherProcessPlaying
        self.playingProcessNames = playingProcessNames
        permission = SilentStartDetector(timeout: tunables.permissionTimeout, now: uptime())

        source.onSamples = { samples in
            buffer.append(samples)
            recorder?.appendAudio(samples)
        }
        // The watchdog counts every callback; the meter gets the coalesced stream (one main-actor hop per visible
        // change instead of ~100 per second).
        let levelMeter = levelMeter
        source.onLevel = { level in levelMeter.record(level) }
        let levels = source.levelUpdates(maxRate: Self.meterRate, quantize: LevelMeterScale.quantize)
        Task { [weak store] in
            for await level in levels {
                // A late value from a capture that has stopped meanwhile must not light the meter.
                guard let store, store.isCapturing || level == 0 else { continue }
                store.level = level
            }
        }
        source.onDefaultOutputChanged = { [weak self] in
            Task { @MainActor in self?.restart() }
        }
        observeSleepAndWake()
    }

    /// Listening (re)starts: drops a pending retry and starts the watchdog over.
    func listeningStarted() {
        cancelRetry()
        watchdog = CaptureWatchdog(tunables: tunables, now: uptime())
        permission.listeningStarted()
    }

    /// Returns whether the capture runs (it may already have been running).
    @discardableResult
    func start() -> Bool {
        guard !store.isCapturing else { return true }
        guard let delegate, delegate.captureCanStart else { return false }
        buffer.clear()
        // Switching models or output devices restarts capture, but it remains the same session.
        delegate.captureWillStart()
        do {
            try source.start()
        } catch {
            let message = error.localizedDescription
            logger.error("System audio capture failed to start: \(message, privacy: .public)")
            if (error as? AudioCaptureError)?.isPermissionDenied == true {
                store.post(SystemAudioPermission.deniedMessage, from: .capture, action: .openSystemAudioSettings)
            } else {
                store.post(message, from: .capture)
            }
            return false
        }
        store.clear(.capture)
        store.isCapturing = true
        delegate.captureDidStart()
        startWatchdog()
        return true
    }

    func stop() {
        stopWatchdog()
        delegate?.captureWillStop()
        source.stop()
        delegate?.captureSourceDidStop()
        buffer.clear()
        store.isCapturing = false
        store.level = 0
        delegate?.captureDidStop()
    }

    /// Rebuilds the system audio tap within the same session: the default output device changed, or the watchdog
    /// found the capture silent. The microphone keeps running; `MicrophoneChannel.start` re-anchors its clock to the
    /// restarted stream. If the tap can't be created again, retries with a growing delay.
    func restart() {
        guard store.isCapturing else { return }
        stopWatchdog()
        delegate?.captureWillStop()
        source.stop()
        store.isCapturing = false
        if !start() { retryStart(delays: tunables.startDelays(initial: tunables.restartRetryDelay)) }
    }

    /// Starts the capture after each of `delays` in turn until it runs. When all attempts failed, stops listening
    /// (ending the session) and leaves the error on screen.
    private func retryStart(delays: [TimeInterval]) {
        captureRetryTask?.cancel()
        guard let delay = delays.first else {
            captureRetryTask = nil
            if !store.isCapturing {
                logger.error("Giving up restarting the capture")
                delegate?.captureGaveUp()
            }
            return
        }
        captureRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            captureRetryTask = nil
            // Paused meanwhile, or already running again. While the engine (re)loads, its completion starts the capture.
            guard store.wantsListening, !store.isCapturing, delegate?.captureCanStart == true else { return }
            if !start() { retryStart(delays: Array(delays.dropFirst())) }
        }
    }

    func cancelRetry() {
        captureRetryTask?.cancel()
        captureRetryTask = nil
    }

    // MARK: - Sleep and wake

    private func observeSleepAndWake() {
        let center = NSWorkspace.shared.notificationCenter
        // Switching to another user takes the audio devices away from this login session, like sleep does.
        let suspend = [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
        let resume = [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification]
        for name in suspend {
            powerObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.suspend() }
            })
        }
        for name in resume {
            powerObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resume() }
            })
        }
    }

    /// The Mac is about to sleep, or the user switched to another login session: stop the system and microphone
    /// capture cleanly (the half-finished sentences are saved) but keep the session and `wantsListening`, so
    /// `resume()` continues the same meeting.
    func suspend() {
        cancelRetry()
        guard store.isCapturing else { return }
        logger.notice("Suspending the capture (sleep or login session switch)")
        stop()
    }

    /// The Mac woke up, or this login session is active again. The tap, its aggregate device and the microphone
    /// engine may be dead or bound to a device that is gone, so both captures are rebuilt through the regular start
    /// path once the devices have settled.
    ///
    /// The session timeline skips the time asleep: it is the system buffer's sample count, which pauses with the
    /// capture, so sentence times stay positions in the archived audio (which has no gap either). The microphone
    /// clock re-anchors to it when the microphone starts again.
    func resume() {
        // No willSleep arrived (or it came too late): tear down what is left of the old capture.
        if store.isCapturing { stop() }
        guard store.wantsListening else { return }
        logger.notice("Resuming the capture after wake or login session switch")
        retryStart(delays: tunables.startDelays(initial: tunables.wakeDelay))
    }

    // MARK: - Silence watchdog

    private static var silenceNotice: String {
        String(localized: "No sound is coming through although another app is playing audio. Restarting the system audio capture…")
    }

    private func startWatchdog() {
        watchdogTask?.cancel()
        _ = levelMeter.drain()
        watchdog.captureStarted(at: uptime())
        permission.captureStarted(at: uptime())
        let interval = tunables.watchdogInterval
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { return }
                checkCapture()
            }
        }
    }

    private func stopWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    private func checkCapture() {
        guard store.isCapturing else { return }
        let (callbacks, peak) = levelMeter.drain()
        let tick = CaptureWatchdog.Tick(now: uptime(), callbacks: callbacks, peak: peak)
        // Asked at most once per tick (it queries Core Audio), and only when nothing audible arrived.
        var playing: Bool?
        let outputRunning = {
            if let playing { return playing }
            let running = self.otherProcessPlaying()
            playing = running
            return running
        }
        switch permission.tick(tick, outputRunning: outputRunning) {
        case .none:
            break
        case .suspectDenied:
            logger.notice("Only digital silence while another app plays: System Audio Recording is probably not allowed")
            store.post(SystemAudioPermission.deniedMessage, from: .capturePermission, severity: .warning, action: .openSystemAudioSettings)
        case .heard:
            logger.notice("System audio is audible; the permission works")
            store.clear(.capturePermission)
        }
        let action = watchdog.tick(tick, outputRunning: outputRunning)
        switch action {
        case .none:
            break
        case let .rebuild(reason, notify):
            let playing = playingProcessNames().joined(separator: ", ")
            let rebuilds = watchdog.rebuilds
            logger.notice("System audio \(reason.rawValue, privacy: .public) while \(playing, privacy: .public) play; rebuilding the tap (rebuild \(rebuilds))")
            if notify { store.post(Self.silenceNotice, from: .captureSilence, severity: .warning) }
            restart()
        case .recovered:
            logger.notice("System audio is back")
            store.clear(.captureSilence)
        }
    }
}
