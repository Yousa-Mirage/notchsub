import Foundation

/// Infers a missing System Audio Recording permission while listening.
///
/// macOS offers no public way to read this permission (see `SystemAudioPermission`). A denied process tap is created
/// and runs, but every sample it delivers is exactly zero. Real playback, even near-silent room tone or a meeting
/// app's comfort noise, is almost never exactly zero, so digital silence for `CaptureTunables.permissionTimeout`
/// seconds while another app runs audio output suggests the permission is off.
///
/// A meeting app can still output exact zeros while nobody speaks, so the notice is a warning, it is withdrawn as
/// soon as sound arrives, and once NotchSub has heard sound the permission is known to work and the detector stays
/// quiet for the rest of the run. It is separate from `CaptureWatchdog`, whose silent rebuilds go on unannounced.
///
/// Pure logic: the caller feeds the watchdog's ticks and shows or withdraws the notice.
struct SilentStartDetector {
    enum Action: Equatable, Sendable {
        case none
        /// Digital silence for the timeout while another app plays: tell the user about the permission.
        case suspectDenied
        /// Sound arrived after `suspectDenied`: withdraw the notice.
        case heard
    }

    let timeout: TimeInterval
    /// Sound has arrived since launch, so the permission is granted.
    private(set) var hasHeardSound = false
    private var lastTick: TimeInterval
    /// Start of the current stretch of digital silence while another app runs output.
    private var silentSince: TimeInterval?
    private var notified = false

    init(timeout: TimeInterval = CaptureTunables.standard.permissionTimeout, now: TimeInterval) {
        self.timeout = timeout
        lastTick = now
    }

    /// Listening (re)started: the previous run's notice is gone, so it may be shown again.
    mutating func listeningStarted() {
        notified = false
    }

    /// The capture (re)started: the silent stretch starts over.
    mutating func captureStarted(at now: TimeInterval) {
        lastTick = now
        silentSince = nil
    }

    /// `outputRunning` tells whether another app runs audio output; it is asked only while nothing has been heard.
    mutating func tick(_ tick: CaptureWatchdog.Tick, outputRunning: () -> Bool) -> Action {
        let intervalStart = lastTick
        lastTick = tick.now
        if tick.callbacks > 0, tick.peak > 0 {
            hasHeardSound = true
            silentSince = nil
            defer { notified = false }
            return notified ? .heard : .none
        }
        guard !hasHeardSound, !notified else { return .none }
        guard outputRunning() else {
            silentSince = nil
            return .none
        }
        let since = silentSince ?? intervalStart
        silentSince = since
        guard tick.now - since >= timeout else { return .none }
        notified = true
        return .suspectDenied
    }
}
