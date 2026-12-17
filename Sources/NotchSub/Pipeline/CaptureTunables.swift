import Foundation

/// Thresholds that keep the audio capture alive: the silence watchdog (`CaptureWatchdog`) and the rebuilds after
/// sleep/wake or a failed restart. Kept together so they can move into hidden settings later (stage 8, item 5).
struct CaptureTunables: Equatable, Sendable {
    /// How often the watchdog looks at the system capture (seconds).
    var watchdogInterval: TimeInterval = 1
    /// RMS at or below this counts as silence (−100 dBFS). A dead tap delivers digital silence (zeros); real
    /// playback, even a quiet room tone or a meeting app's comfort noise, is far above it.
    var silenceLevel: Float = 1e-5
    /// Rebuild the tap when only silence arrives for this long while another app keeps audio output running.
    var silenceTimeout: TimeInterval = 30
    /// Suspect a missing System Audio Recording permission after this long of digital silence (exact zeros) while
    /// another app keeps audio output running, as long as no sound has been heard since launch (`SilentStartDetector`).
    var permissionTimeout: TimeInterval = 8
    /// Rebuild the tap when no audio callbacks arrive at all for this long while another app keeps audio output running.
    var stallTimeout: TimeInterval = 5
    /// Minimum wait after a watchdog rebuild that did not bring sound back; doubles with each further rebuild.
    var rebuildBackoff: TimeInterval = 30
    /// Upper bound of the doubling backoff.
    var rebuildBackoffMax: TimeInterval = 600
    /// After waking up (or switching back to this login session), wait this long before rebuilding the capture:
    /// audio devices reappear a moment after the notification.
    var wakeDelay: TimeInterval = 2
    /// When the capture can't start again (after wake or a rebuild), wait this long before the first retry; doubles per retry.
    var restartRetryDelay: TimeInterval = 2
    /// Start attempts after wake or a failed rebuild before giving up (the error stays on screen).
    var restartAttempts = 4

    static let standard = CaptureTunables()

    /// Delays before each start attempt, the first one being `initial`, each next one twice the previous.
    func startDelays(initial: TimeInterval) -> [TimeInterval] {
        (0 ..< max(restartAttempts, 1)).map { initial * pow(2, Double($0)) }
    }
}
