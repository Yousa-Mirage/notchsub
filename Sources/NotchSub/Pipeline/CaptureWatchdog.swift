import Foundation

/// Decides when the system audio capture has quietly stopped working and must be rebuilt.
///
/// After an audio server hiccup or a device glitch a process tap can keep "running" while it delivers only digital
/// silence, or stop calling back altogether. Silence by itself is normal (nothing plays, or a quiet meeting), so the
/// watchdog acts only while another app keeps audio output running for the whole silent stretch.
///
/// Meeting apps keep their output running while nobody speaks, so a long quiet stretch in a meeting can still look
/// like a dead tap. A rebuild is cheap (the session and the transcript continue) and backs off exponentially while
/// nothing is heard. Only a stalled capture is shown to the user, at most once until sound is heard again.
///
/// Pure logic: the caller feeds one `Tick` every `CaptureTunables.watchdogInterval` seconds and performs the action.
struct CaptureWatchdog {
    enum Reason: String, Equatable, Sendable {
        /// The capture stopped calling back.
        case stalled
        /// The capture delivers only silence.
        case silent
    }

    enum Action: Equatable, Sendable {
        case none
        /// Rebuild the system capture. `notify`: tell the user (the first stall since sound was last heard).
        case rebuild(Reason, notify: Bool)
        /// Sound is back after a notified rebuild: withdraw the notice.
        case recovered
    }

    /// What the capture delivered since the previous tick.
    struct Tick: Equatable, Sendable {
        /// Monotonic time (seconds).
        var now: TimeInterval
        /// Number of level callbacks (one per captured audio buffer).
        var callbacks: Int
        /// Highest RMS level among them.
        var peak: Float
    }

    let tunables: CaptureTunables
    private var lastTick: TimeInterval
    /// Start of the current stretch in which another app plays but only silence arrives.
    private var silentSince: TimeInterval?
    /// Start of the current stretch in which another app plays but no callbacks arrive.
    private var stalledSince: TimeInterval?
    /// Rebuilds since sound was last heard (drives the backoff).
    private(set) var rebuilds = 0
    private var nextRebuildAllowed = -TimeInterval.infinity
    private var notified = false

    init(tunables: CaptureTunables = .standard, now: TimeInterval) {
        self.tunables = tunables
        lastTick = now
    }

    /// The capture (re)started: the silent stretch starts over; the backoff and the notice state carry on.
    mutating func captureStarted(at now: TimeInterval) {
        lastTick = now
        silentSince = nil
        stalledSince = nil
    }

    /// `outputRunning` tells whether another app is running audio output; it is evaluated only when nothing
    /// audible arrived (it queries Core Audio).
    mutating func tick(_ tick: Tick, outputRunning: () -> Bool) -> Action {
        // The silent stretch began with the interval that ended at this tick.
        let intervalStart = lastTick
        lastTick = tick.now

        if tick.callbacks > 0, tick.peak > tunables.silenceLevel {
            silentSince = nil
            stalledSince = nil
            rebuilds = 0
            nextRebuildAllowed = -.infinity
            defer { notified = false }
            return notified ? .recovered : .none
        }
        guard outputRunning() else {
            // Nothing plays: silence (or an idle capture) is expected.
            silentSince = nil
            stalledSince = nil
            return .none
        }
        silentSince = silentSince ?? intervalStart
        stalledSince = tick.callbacks == 0 ? stalledSince ?? intervalStart : nil

        let reason: Reason
        if let stalledSince, tick.now - stalledSince >= tunables.stallTimeout {
            reason = .stalled
        } else if let silentSince, tick.now - silentSince >= tunables.silenceTimeout {
            reason = .silent
        } else {
            return .none
        }
        guard tick.now >= nextRebuildAllowed else { return .none }
        rebuilds += 1
        nextRebuildAllowed = tick.now + backoff(afterRebuilds: rebuilds)
        // Only a stall is told to the user. A silent tap looks exactly like a meeting app playing digital silence
        // while nobody speaks, so silent rebuilds stay quiet (they are logged).
        let notify = reason == .stalled && !notified
        if notify { notified = true }
        return .rebuild(reason, notify: notify)
    }

    /// The minimum wait after the `rebuilds`-th rebuild in a row before the next one.
    func backoff(afterRebuilds rebuilds: Int) -> TimeInterval {
        min(tunables.rebuildBackoff * pow(2, Double(max(rebuilds - 1, 0))), tunables.rebuildBackoffMax)
    }
}

/// Collects the capture's level callbacks between two watchdog ticks. Written on the audio queue, drained on the main actor.
final class CaptureLevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var callbacks = 0
    private var peak: Float = 0

    func record(_ level: Float) {
        lock.withLock {
            callbacks += 1
            peak = max(peak, level)
        }
    }

    /// What arrived since the previous call.
    func drain() -> (callbacks: Int, peak: Float) {
        lock.withLock {
            defer {
                callbacks = 0
                peak = 0
            }
            return (callbacks, peak)
        }
    }
}
